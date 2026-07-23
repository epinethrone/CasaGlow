import CoreFoundation
import Combine
import Foundation
import SwiftUI
import UIKit

// MARK: - Lossless Home Assistant JSON

/// Home Assistant integrations can add automation fields faster than CasaGlow
/// ships releases. This value tree lets the visual editor preserve every
/// unknown field while still presenting friendly controls for common ones.
enum HAJSONValue: Codable, Equatable {
    case object([String: HAJSONValue])
    case array([HAJSONValue])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    nonisolated init(any value: Any) {
        switch value {
        case let dictionary as [String: Any]:
            self = .object(dictionary.mapValues(HAJSONValue.init(any:)))
        case let array as [Any]:
            self = .array(array.map(HAJSONValue.init(any:)))
        case let string as String:
            self = .string(string)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else {
                self = .number(number.doubleValue)
            }
        case _ as NSNull:
            self = .null
        default:
            self = .string(String(describing: value))
        }
    }

    var anyValue: Any {
        switch self {
        case .object(let value):
            return value.mapValues(\.anyValue)
        case .array(let value):
            return value.map(\.anyValue)
        case .string(let value):
            return value
        case .number(let value):
            return value
        case .bool(let value):
            return value
        case .null:
            return NSNull()
        }
    }

    var objectValue: [String: HAJSONValue]? {
        guard case .object(let object) = self else { return nil }
        return object
    }

    var arrayValue: [HAJSONValue]? {
        guard case .array(let array) = self else { return nil }
        return array
    }

    func prettyJSONString() -> String {
        guard JSONSerialization.isValidJSONObject(anyValue),
              let data = try? JSONSerialization.data(
                withJSONObject: anyValue,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              )
        else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    static func parseObject(_ text: String) throws -> HAJSONValue {
        let data = Data(text.utf8)
        let object = try JSONSerialization.jsonObject(with: data)
        guard object is [String: Any] else {
            throw AutomationEditorError.invalidJSON("The top level must be a JSON object.")
        }
        return HAJSONValue(any: object)
    }
}

enum AutomationBlockGroup: String, CaseIterable, Identifiable {
    case trigger
    case condition
    case action

    var id: Self { self }

    var title: String {
        switch self {
        case .trigger: "When"
        case .condition: "And if"
        case .action: "Then"
        }
    }

    var singularTitle: String {
        switch self {
        case .trigger: "Trigger"
        case .condition: "Condition"
        case .action: "Action"
        }
    }

    var explanation: String {
        switch self {
        case .trigger: "Any trigger can start this automation."
        case .condition: "All conditions must be true."
        case .action: "Actions run from top to bottom."
        }
    }

    var symbol: String {
        switch self {
        case .trigger: "bolt.fill"
        case .condition: "checkmark.circle.fill"
        case .action: "play.fill"
        }
    }
}

struct AutomationBlock: Identifiable, Equatable {
    let id: UUID
    var configuration: [String: HAJSONValue]

    init(id: UUID = UUID(), configuration: [String: HAJSONValue]) {
        self.id = id
        self.configuration = configuration
    }

    func string(_ key: String) -> String? {
        guard case .string(let value) = configuration[key] else { return nil }
        return value
    }

    func bool(_ key: String) -> Bool? {
        guard case .bool(let value) = configuration[key] else { return nil }
        return value
    }

    func nestedString(_ firstKey: String, _ secondKey: String) -> String? {
        guard case .object(let object) = configuration[firstKey],
              case .string(let value) = object[secondKey]
        else { return nil }
        return value
    }

    func nestedValue(_ firstKey: String, _ secondKey: String) -> HAJSONValue? {
        guard case .object(let object) = configuration[firstKey] else { return nil }
        return object[secondKey]
    }

    mutating func setString(_ value: String, for key: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            configuration.removeValue(forKey: key)
        } else {
            configuration[key] = .string(trimmed)
        }
    }

    mutating func setBool(_ value: Bool, for key: String) {
        configuration[key] = .bool(value)
    }

    mutating func setNestedString(
        _ value: String,
        firstKey: String,
        secondKey: String
    ) {
        var object = configuration[firstKey]?.objectValue ?? [:]
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            object.removeValue(forKey: secondKey)
        } else {
            object[secondKey] = .string(trimmed)
        }
        if object.isEmpty {
            configuration.removeValue(forKey: firstKey)
        } else {
            configuration[firstKey] = .object(object)
        }
    }

    mutating func setNestedValue(
        _ value: HAJSONValue?,
        firstKey: String,
        secondKey: String
    ) {
        var object = configuration[firstKey]?.objectValue ?? [:]
        object[secondKey] = value
        if value == nil {
            object.removeValue(forKey: secondKey)
        }
        if object.isEmpty {
            configuration.removeValue(forKey: firstKey)
        } else {
            configuration[firstKey] = .object(object)
        }
    }

    func kind(in group: AutomationBlockGroup) -> String {
        switch group {
        case .trigger:
            return string("trigger") ?? string("platform") ?? "custom"
        case .condition:
            return string("condition") ?? "custom"
        case .action:
            if string("action") != nil || string("service") != nil { return "service" }
            if configuration["delay"] != nil { return "delay" }
            if configuration["wait_template"] != nil { return "wait_template" }
            if configuration["wait_for_trigger"] != nil { return "wait_for_trigger" }
            if configuration["if"] != nil { return "if" }
            if configuration["choose"] != nil { return "choose" }
            if configuration["repeat"] != nil { return "repeat" }
            if configuration["parallel"] != nil { return "parallel" }
            if configuration["variables"] != nil { return "variables" }
            if configuration["event"] != nil { return "event" }
            if configuration["stop"] != nil { return "stop" }
            if configuration["condition"] != nil { return "condition" }
            if configuration["device_id"] != nil { return "device" }
            return "custom"
        }
    }

    func displayTitle(in group: AutomationBlockGroup) -> String {
        if let alias = string("alias"), !alias.isEmpty { return alias }

        switch (group, kind(in: group)) {
        case (.trigger, "state"):
            return "State changes"
        case (.trigger, "time"):
            return "At a time"
        case (.trigger, "numeric_state"):
            return "Numeric value"
        case (.trigger, "sun"):
            return "Sunrise or sunset"
        case (.trigger, "event"):
            return "Home Assistant event"
        case (.trigger, "homeassistant"):
            return "Home Assistant starts or stops"
        case (.trigger, "zone"):
            return "Person enters or leaves a zone"
        case (.trigger, "template"):
            return "Visual rule becomes true"
        case (.condition, "state"):
            return "State is"
        case (.condition, "numeric_state"):
            return "Numeric value is in range"
        case (.condition, "time"):
            return "Within a time window"
        case (.condition, "sun"):
            return "Before or after sun event"
        case (.condition, "zone"):
            return "Person is in a zone"
        case (.condition, "template"):
            return "Visual rule is true"
        case (.condition, "and"):
            return "All nested conditions"
        case (.condition, "or"):
            return "Any nested condition"
        case (.condition, "not"):
            return "Nested condition is false"
        case (.action, "service"):
            return string("action") ?? string("service") ?? "Perform an action"
        case (.action, "delay"):
            return "Wait for a duration"
        case (.action, "wait_template"):
            return "Wait for a visual rule"
        case (.action, "choose"):
            return "Choose between action paths"
        case (.action, "if"):
            return "If, then, otherwise"
        case (.action, "repeat"):
            return "Repeat actions"
        case (.action, "parallel"):
            return "Run actions in parallel"
        case (.action, "wait_for_trigger"):
            return "Wait for a trigger"
        case (.action, "variables"):
            return "Set variables"
        case (.action, "event"):
            return "Fire an event"
        case (.action, "stop"):
            return "Stop this automation"
        case (.action, "condition"):
            return "Check a condition"
        case (_, "device"):
            return "Device \(group.singularTitle.lowercased())"
        default:
            return "Advanced \(group.singularTitle.lowercased())"
        }
    }

    func displaySubtitle(in group: AutomationBlockGroup) -> String {
        let entity = string("entity_id")
            ?? nestedString("target", "entity_id")
        if let entity, !entity.isEmpty { return entity }

        switch (group, kind(in: group)) {
        case (.trigger, "time"):
            return string("at") ?? "Choose a time"
        case (.trigger, "event"):
            return string("event_type") ?? "Choose an event type"
        case (.trigger, "sun"):
            return (string("event") ?? "sunrise").capitalized
        case (.trigger, "template"), (.condition, "template"):
            return "Visual rule"
        case (.condition, "time"):
            return [string("after"), string("before")]
                .compactMap { $0 }
                .joined(separator: " – ")
        case (.action, "delay"):
            if case .string(let delay) = configuration["delay"] { return delay }
            return "Choose a duration"
        case (.action, "wait_template"):
            return "Visual rule"
        case (.action, "event"):
            return string("event") ?? "Choose an event type"
        case (.action, "if"):
            return "Conditional path"
        case (.action, "choose"):
            let count = configuration["choose"]?.arrayValue?.count ?? 0
            return count == 1 ? "1 option" : "\(count) options"
        case (.action, "repeat"):
            return "Loop"
        case (.action, "parallel"):
            let count = configuration["parallel"]?.arrayValue?.count ?? 0
            return count == 1 ? "1 branch" : "\(count) branches"
        case (.action, "wait_for_trigger"):
            let count = configuration["wait_for_trigger"]?.arrayValue?.count ?? 0
            return count == 1 ? "1 trigger" : "\(count) triggers"
        case (.action, "variables"):
            let count = configuration["variables"]?.objectValue?.count ?? 0
            return count == 1 ? "1 variable" : "\(count) variables"
        default:
            return kind(in: group)
                .replacingOccurrences(of: "_", with: " ")
                .capitalized
        }
    }
}

struct AutomationDraft: Equatable {
    var configurationID: String
    var sourceEntityID: String?
    var isNew: Bool
    var alias: String
    var description: String
    var triggers: [AutomationBlock]
    var conditions: [AutomationBlock]
    var actions: [AutomationBlock]
    var mode: String
    var maximumRuns: Int
    var maximumExceeded: String
    var extra: [String: HAJSONValue]

    init(newWithID id: String) {
        configurationID = id
        sourceEntityID = nil
        isNew = true
        alias = ""
        description = ""
        triggers = []
        conditions = []
        actions = []
        mode = "single"
        maximumRuns = 10
        maximumExceeded = "warning"
        extra = [:]
    }

    init(
        configurationID: String,
        sourceEntityID: String?,
        configuration: [String: Any]
    ) {
        self.configurationID = configurationID
        self.sourceEntityID = sourceEntityID
        isNew = false

        var root = configuration.mapValues(HAJSONValue.init(any:))
        alias = Self.takeString("alias", from: &root) ?? ""
        description = Self.takeString("description", from: &root) ?? ""
        mode = Self.takeString("mode", from: &root) ?? "single"
        maximumExceeded = Self.takeString("max_exceeded", from: &root) ?? "warning"
        maximumRuns = Self.takeInteger("max", from: &root) ?? 10

        triggers = Self.takeBlocks(current: "triggers", legacy: "trigger", from: &root)
        conditions = Self.takeBlocks(current: "conditions", legacy: "condition", from: &root)
        actions = Self.takeBlocks(current: "actions", legacy: "action", from: &root)
        extra = root
    }

    var isBlueprint: Bool {
        extra["use_blueprint"] != nil
    }

    var validationMessage: String? {
        if alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Give this automation a name."
        }
        if !isBlueprint && triggers.isEmpty {
            return "Add at least one trigger."
        }
        if !isBlueprint && actions.isEmpty {
            return "Add at least one action."
        }
        return nil
    }

    var configurationObject: [String: Any] {
        var root = extra
        root["alias"] = .string(alias.trimmingCharacters(in: .whitespacesAndNewlines))
        root["description"] = .string(description.trimmingCharacters(in: .whitespacesAndNewlines))

        if !isBlueprint {
            root["triggers"] = .array(
                triggers.map { .object(Self.normalizedTrigger($0.configuration)) }
            )
            root["conditions"] = .array(conditions.map { .object($0.configuration) })
            root["actions"] = .array(
                actions.map { .object(Self.normalizedAction($0.configuration)) }
            )
            root["mode"] = .string(mode)
            if mode == "queued" || mode == "parallel" {
                root["max"] = .number(Double(maximumRuns))
            } else {
                root.removeValue(forKey: "max")
            }
            root["max_exceeded"] = .string(maximumExceeded)
        }

        // The current Home Assistant frontend migrates these singular keys
        // before saving. Never emit both variants.
        root.removeValue(forKey: "trigger")
        root.removeValue(forKey: "condition")
        root.removeValue(forKey: "action")
        return root.mapValues(\.anyValue)
    }

    var jsonValue: HAJSONValue {
        .object(configurationObject.mapValues(HAJSONValue.init(any:)))
    }

    mutating func replace(with value: HAJSONValue) throws {
        guard case .object(let object) = value else {
            throw AutomationEditorError.invalidJSON("The top level must be a JSON object.")
        }
        let wasNew = isNew
        var replacement = AutomationDraft(
            configurationID: configurationID,
            sourceEntityID: sourceEntityID,
            configuration: object.mapValues(\.anyValue)
        )
        replacement.isNew = wasNew
        self = replacement
    }

    private static func takeString(
        _ key: String,
        from root: inout [String: HAJSONValue]
    ) -> String? {
        guard case .string(let value) = root.removeValue(forKey: key) else { return nil }
        return value
    }

    private static func takeInteger(
        _ key: String,
        from root: inout [String: HAJSONValue]
    ) -> Int? {
        guard let value = root.removeValue(forKey: key) else { return nil }
        switch value {
        case .number(let number): return Int(number)
        case .string(let string): return Int(string)
        default: return nil
        }
    }

    private static func takeBlocks(
        current: String,
        legacy: String,
        from root: inout [String: HAJSONValue]
    ) -> [AutomationBlock] {
        let raw = root.removeValue(forKey: current)
            ?? root.removeValue(forKey: legacy)
        guard let raw else { return [] }

        let values: [HAJSONValue]
        if case .array(let array) = raw {
            values = array
        } else {
            values = [raw]
        }
        return values.compactMap { value in
            guard case .object(let object) = value else { return nil }
            return AutomationBlock(configuration: object)
        }
    }

    private static func normalizedTrigger(
        _ configuration: [String: HAJSONValue]
    ) -> [String: HAJSONValue] {
        var configuration = configuration
        if configuration["trigger"] == nil,
           let platform = configuration.removeValue(forKey: "platform") {
            configuration["trigger"] = platform
        }
        return configuration
    }

    private static func normalizedAction(
        _ configuration: [String: HAJSONValue]
    ) -> [String: HAJSONValue] {
        var configuration = configuration
        if configuration["action"] == nil,
           let service = configuration.removeValue(forKey: "service") {
            configuration["action"] = service
        }
        return configuration
    }
}

struct HAEntityChoice: Identifiable, Hashable {
    let id: String
    let name: String
    let state: String
    let iconSlug: String?

    var domain: String {
        id.split(separator: ".", maxSplits: 1).first.map(String.init) ?? ""
    }
}

struct HAServiceChoice: Identifiable, Hashable {
    let id: String
    let name: String
    let description: String
    let fields: [HAServiceFieldChoice]
}

struct HAServiceFieldChoice: Identifiable, Hashable {
    enum Kind: Hashable {
        case text
        case number
        case boolean
        case entity
        case select([String])
    }

    let id: String
    let name: String
    let description: String
    let required: Bool
    let kind: Kind
}

enum AutomationEditorError: Error, LocalizedError {
    case unavailableForEditing
    case invalidJSON(String)

    var errorDescription: String? {
        switch self {
        case .unavailableForEditing:
            return "Home Assistant does not expose an editable configuration ID for this automation."
        case .invalidJSON(let message):
            return message
        }
    }
}

@MainActor
final class AutomationEditorStore: ObservableObject {
    private static var cachedEntities: [HAEntityChoice] = []
    private static var cachedServices: [HAServiceChoice] = []

    @Published var draft: AutomationDraft
    @Published private(set) var entities: [HAEntityChoice] = []
    @Published private(set) var services: [HAServiceChoice] = []
    @Published private(set) var isLoading: Bool
    @Published private(set) var isSaving = false
    @Published var errorMessage: String?
    @Published var saveErrorMessage: String?

    private let automation: CasaGlowAutomation?
    private let api: HomeAssistantAPI
    private var baselineDraft: AutomationDraft
    private var loaded = false

    var hasChanges: Bool {
        draft != baselineDraft
    }

    init(
        automation: CasaGlowAutomation?,
        initialConfiguration: [String: Any]? = nil,
        api: HomeAssistantAPI? = nil
    ) {
        self.automation = automation
        self.api = api ?? HomeAssistantAPI(
            baseURLString: CasaSecrets.haBaseURLString,
            token: CasaSecrets.haToken
        )
        entities = Self.cachedEntities
        services = Self.cachedServices

        let initialDraft: AutomationDraft
        if let automation,
           let configurationID = automation.configurationID,
           let initialConfiguration {
            initialDraft = AutomationDraft(
                configurationID: configurationID,
                sourceEntityID: automation.id,
                configuration: initialConfiguration
            )
            isLoading = false
        } else {
            let newID = String(Int(Date().timeIntervalSince1970 * 1_000))
            var placeholder = AutomationDraft(
                newWithID: automation?.configurationID ?? newID
            )
            if let automation {
                placeholder.sourceEntityID = automation.id
                placeholder.isNew = false
                placeholder.alias = automation.name
            }
            initialDraft = placeholder
            isLoading = automation != nil
        }
        draft = initialDraft
        baselineDraft = initialDraft
    }

    func load() async {
        guard !loaded else { return }
        loaded = true

        Task { [weak self] in
            await self?.loadEditorCatalogs()
        }

        guard isLoading else { return }

        do {
            if let automation {
                guard let configurationID = automation.configurationID else {
                    throw AutomationEditorError.unavailableForEditing
                }
                let configuration = try await api.fetchAutomationConfiguration(
                    id: configurationID
                )
                let loadedDraft = AutomationDraft(
                    configurationID: configurationID,
                    sourceEntityID: automation.id,
                    configuration: configuration
                )
                draft = loadedDraft
                baselineDraft = loadedDraft
            }
            isLoading = false
            errorMessage = nil
        } catch is CancellationError {
            return
        } catch {
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }

    private func loadEditorCatalogs() async {
        if !Self.cachedEntities.isEmpty, !Self.cachedServices.isEmpty {
            entities = Self.cachedEntities
            services = Self.cachedServices
            return
        }

        do {
            async let statesRequest = api.fetchAllStates()
            async let servicesRequest = api.fetchServiceDescriptions()
            let (states, serviceDescriptions) = try await (
                statesRequest,
                servicesRequest
            )
            let parsedEntities = Self.parseEntities(states)
            let parsedServices = Self.parseServices(serviceDescriptions)
            Self.cachedEntities = parsedEntities
            Self.cachedServices = parsedServices
            entities = parsedEntities
            services = parsedServices
        } catch {
            // Catalogs enhance pickers but aren't required to view or edit the
            // automation's existing configuration.
        }
    }

    func save() async -> Bool {
        guard !isSaving, draft.validationMessage == nil else { return false }
        isSaving = true
        saveErrorMessage = nil
        defer { isSaving = false }

        do {
            try await api.saveAutomationConfiguration(
                id: draft.configurationID,
                configuration: draft.configurationObject
            )
            draft.isNew = false
            baselineDraft = draft
            return true
        } catch is CancellationError {
            return false
        } catch {
            saveErrorMessage = error.localizedDescription
            return false
        }
    }

    private static func parseEntities(_ states: [[String: Any]]) -> [HAEntityChoice] {
        states.compactMap { state in
            guard let id = state["entity_id"] as? String else { return nil }
            let attributes = state["attributes"] as? [String: Any] ?? [:]
            let name = (attributes["friendly_name"] as? String)
                ?? id.replacingOccurrences(of: "_", with: " ")
            return HAEntityChoice(
                id: id,
                name: name,
                state: state["state"] as? String ?? "",
                iconSlug: MDIIconRegistry.slug(
                    from: attributes["icon"] as? String
                )
            )
        }
        .sorted {
            let domainOrder = $0.domain.localizedStandardCompare($1.domain)
            if domainOrder != .orderedSame { return domainOrder == .orderedAscending }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private static func parseServices(_ payload: [[String: Any]]) -> [HAServiceChoice] {
        payload.flatMap { domainPayload -> [HAServiceChoice] in
            guard
                let domain = domainPayload["domain"] as? String,
                let services = domainPayload["services"] as? [String: Any]
            else { return [] }

            return services.compactMap { service, rawDescription in
                let metadata = rawDescription as? [String: Any] ?? [:]
                let displayName = metadata["name"] as? String
                    ?? service.replacingOccurrences(of: "_", with: " ").capitalized
                return HAServiceChoice(
                    id: "\(domain).\(service)",
                    name: displayName,
                    description: metadata["description"] as? String ?? "",
                    fields: parseServiceFields(metadata["fields"])
                )
            }
        }
        .sorted {
            $0.id.localizedStandardCompare($1.id) == .orderedAscending
        }
    }

    private static func parseServiceFields(_ rawFields: Any?) -> [HAServiceFieldChoice] {
        guard let fields = rawFields as? [String: Any] else { return [] }
        return fields.compactMap { fieldID, rawField in
            let field = rawField as? [String: Any] ?? [:]
            let selector = field["selector"] as? [String: Any] ?? [:]
            let kind: HAServiceFieldChoice.Kind

            if selector["boolean"] != nil {
                kind = .boolean
            } else if selector["number"] != nil {
                kind = .number
            } else if selector["entity"] != nil || selector["device"] != nil {
                kind = .entity
            } else if let select = selector["select"] as? [String: Any] {
                let rawOptions = select["options"] as? [Any] ?? []
                let options = rawOptions.compactMap { option -> String? in
                    if let string = option as? String { return string }
                    if let object = option as? [String: Any] {
                        return object["value"] as? String
                    }
                    return nil
                }
                kind = options.isEmpty ? .text : .select(options)
            } else {
                kind = .text
            }

            return HAServiceFieldChoice(
                id: fieldID,
                name: field["name"] as? String
                    ?? fieldID.replacingOccurrences(of: "_", with: " ").capitalized,
                description: field["description"] as? String ?? "",
                required: field["required"] as? Bool ?? false,
                kind: kind
            )
        }
        .sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}

// MARK: - Native automation editor

struct CasaGlowAutomationEditor: View {
    let automation: CasaGlowAutomation?
    let onSaved: () async -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var store: AutomationEditorStore
    @State private var showsAutomationJSON = false

    init(
        automation: CasaGlowAutomation?,
        initialConfiguration: [String: Any]? = nil,
        onSaved: @escaping () async -> Void
    ) {
        self.automation = automation
        self.onSaved = onSaved
        _store = StateObject(
            wrappedValue: AutomationEditorStore(
                automation: automation,
                initialConfiguration: initialConfiguration
            )
        )
    }

    var body: some View {
        NavigationStack {
            ZStack {
                editorBackground

                if let error = store.errorMessage {
                    ContentUnavailableView {
                        Label("Can’t Edit Automation", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Close") { dismiss() }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                    }
                    .foregroundStyle(.white)
                } else {
                    editorContent
                        .redacted(reason: store.isLoading ? .placeholder : [])
                        .allowsHitTesting(!store.isLoading)
                }
            }
            .navigationTitle(store.draft.isNew ? "New Automation" : "Edit Automation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .frame(width: 30, height: 30)
                    }
                    .controlSize(.mini)
                    .tint(.white)
                    .accessibilityLabel("Cancel")
                }

                ToolbarItemGroup(placement: .confirmationAction) {
                    Menu {
                        Button {
                            showsAutomationJSON = true
                        } label: {
                            Label("JSON Fallback", systemImage: "curlybraces")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 15, weight: .bold))
                            .frame(width: 30, height: 30)
                    }
                    .controlSize(.mini)
                    .tint(.white)
                    .accessibilityLabel("Automation options")

                    if store.hasChanges {
                        Button {
                            Task {
                                if await store.save() {
                                    await onSaved()
                                    dismiss()
                                }
                            }
                        } label: {
                            if store.isSaving {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 17, weight: .bold))
                            }
                        }
                        .buttonStyle(.glassProminent)
                        .tint(.orange)
                        .buttonBorderShape(.circle)
                        .disabled(
                            store.isLoading
                                || store.isSaving
                                || store.draft.validationMessage != nil
                        )
                        .accessibilityLabel("Save automation")
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .task { await store.load() }
        .navigationDestination(isPresented: $showsAutomationJSON) {
            AutomationDocumentJSONEditor(draft: $store.draft)
        }
    }

    private var editorBackground: some View {
        ZStack {
            LinearGradient(
                colors: CasaGlowDashboardView.Palette.backgroundGradientColors,
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Rectangle()
                .fill(.ultraThinMaterial)
                .opacity(0.55)
        }
        .ignoresSafeArea()
    }

    private var editorContent: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                identityCard

                if store.draft.isBlueprint {
                    blueprintCard
                } else {
                    flowSection(.trigger)
                    flowSection(.condition)
                    flowSection(.action)
                    behaviorCard
                }

                if let validation = store.draft.validationMessage {
                    Label(validation, systemImage: "info.circle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 4)
                }

                if let error = store.saveErrorMessage {
                    Label(error, systemImage: "exclamationmark.circle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 4)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 48)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
    }

    private var identityCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            TextField("Automation name", text: $store.draft.alias)
                .font(.title2.weight(.bold))
                .foregroundStyle(.white)
                .textInputAutocapitalization(.sentences)

            Divider().overlay(Color.white.opacity(0.12))

            TextField(
                "Add a description",
                text: $store.draft.description,
                axis: .vertical
            )
            .font(.subheadline)
            .foregroundStyle(.white.opacity(0.76))
            .lineLimit(2...5)
        }
        .padding(18)
        .background(
            Color.black.opacity(0.20),
            in: RoundedRectangle(cornerRadius: 24, style: .continuous)
        )
    }

    private var blueprintCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Blueprint automation", systemImage: "doc.badge.gearshape")
                .font(.headline.weight(.semibold))
                .foregroundStyle(.white)
            Text("CasaGlow preserves this blueprint and all of its inputs. Use the Developer JSON fallback below only for blueprint-specific fields that are not available as visual controls.")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.58))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .background(
            Color.black.opacity(0.20),
            in: RoundedRectangle(cornerRadius: 24, style: .continuous)
        )
    }

    private func flowSection(_ group: AutomationBlockGroup) -> some View {
        let blocks = blocksBinding(for: group)
        return VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                Image(systemName: group.symbol)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(CasaGlowDashboardView.Palette.glyphAmber)
                    .frame(width: 34, height: 34)
                    .background(Color.black.opacity(0.16), in: Circle())

                VStack(alignment: .leading, spacing: 1) {
                    Text(group.title)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)
                    Text(group.explanation)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.5))
                }
            }

            if blocks.wrappedValue.isEmpty {
                Text(group == .condition ? "No conditions — it always continues." : "Nothing added yet.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .background(
                        Color.black.opacity(0.13),
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                    )
            } else {
                VStack(spacing: 9) {
                    ForEach(Array(blocks.wrappedValue.indices), id: \.self) { index in
                        AutomationCanvasBlockView(
                            group: group,
                            block: blockBinding(
                                for: AutomationEditTarget(group: group, index: index)
                            ),
                            entities: store.entities,
                            services: store.services,
                            depth: 0,
                            canMoveUp: index > 0,
                            canMoveDown: index + 1 < blocks.wrappedValue.count,
                            onDuplicate: {
                                var updated = blocksBinding(for: group).wrappedValue
                                guard updated.indices.contains(index) else { return }
                                updated.insert(
                                    AutomationBlock(
                                        configuration: updated[index].configuration
                                    ),
                                    at: index + 1
                                )
                                blocksBinding(for: group).wrappedValue = updated
                            },
                            onMoveUp: {
                                moveBlock(group: group, from: index, to: index - 1)
                            },
                            onMoveDown: {
                                moveBlock(group: group, from: index, to: index + 1)
                            },
                            onDelete: {
                                var updated = blocksBinding(for: group).wrappedValue
                                guard updated.indices.contains(index) else { return }
                                updated.remove(at: index)
                                blocksBinding(for: group).wrappedValue = updated
                            }
                        )
                    }
                }
            }

            Menu {
                ForEach(AutomationBlockTemplate.options(for: group)) { option in
                    Button {
                        var updated = blocks.wrappedValue
                        updated.append(option.block)
                        blocks.wrappedValue = updated
                    } label: {
                        Label(option.title, systemImage: option.symbol)
                    }
                }
            } label: {
                Label(group.singularTitle, systemImage: "plus")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
            }
            .buttonStyle(.glass)
            .tint(.orange)
        }
    }

    private var behaviorCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Run behavior")
                .font(.headline.weight(.semibold))
                .foregroundStyle(.white)

            VStack(spacing: 0) {
                Menu {
                    Button {
                        store.draft.mode = "single"
                    } label: {
                        Label("Ignore New Triggers", systemImage: "nosign")
                    }
                    Button {
                        store.draft.mode = "restart"
                    } label: {
                        Label("Restart", systemImage: "arrow.clockwise")
                    }
                    Button {
                        store.draft.mode = "queued"
                    } label: {
                        Label(
                            "Queue",
                            systemImage: "text.line.first.and.arrowtriangle.forward"
                        )
                    }
                    Button {
                        store.draft.mode = "parallel"
                    } label: {
                        Label(
                            "Run Together",
                            systemImage: "arrow.trianglehead.branch"
                        )
                    }
                } label: {
                    settingsMenuRow(
                        title: "When already running",
                        value: modeMenuTitle,
                        symbol: modeSymbol
                    )
                }

                if store.draft.mode == "queued" || store.draft.mode == "parallel" {
                    Divider().overlay(Color.white.opacity(0.09))

                    Stepper(
                        value: $store.draft.maximumRuns,
                        in: 1...100
                    ) {
                        HStack(spacing: 12) {
                            Image(systemName: "number")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.72))
                                .frame(width: 24)

                            Text("Maximum runs")
                                .font(.subheadline)
                                .foregroundStyle(.white)

                            Spacer()

                            Text("\(store.draft.maximumRuns)")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.white.opacity(0.62))
                        }
                    }
                    .tint(.white)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 54)

                    Divider().overlay(Color.white.opacity(0.09))

                    Menu {
                        Button("Show Warning") {
                            store.draft.maximumExceeded = "warning"
                        }
                        Button("Stay Silent") {
                            store.draft.maximumExceeded = "silent"
                        }
                        Button("Report Error") {
                            store.draft.maximumExceeded = "error"
                        }
                        Button("Debug Log") {
                            store.draft.maximumExceeded = "debug"
                        }
                    } label: {
                        settingsMenuRow(
                            title: "At the limit",
                            value: maximumExceededTitle,
                            symbol: "exclamationmark.circle"
                        )
                    }
                }
            }
            .background(
                Color.white.opacity(0.055),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )

            Text(modeExplanation)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.52))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .background(
            Color.black.opacity(0.20),
            in: RoundedRectangle(cornerRadius: 24, style: .continuous)
        )
    }

    private func settingsMenuRow(
        title: String,
        value: String,
        symbol: String
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white.opacity(0.72))
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(.white)
                Text(value)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.52))
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            Image(systemName: "chevron.up.chevron.down")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.white.opacity(0.42))
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 58)
        .contentShape(Rectangle())
    }

    private var advancedCard: some View {
        NavigationLink {
            AutomationDocumentJSONEditor(draft: $store.draft)
        } label: {
            HStack(spacing: 13) {
                Image(systemName: "curlybraces")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(CasaGlowDashboardView.Palette.glyphAmber)
                    .frame(width: 40, height: 40)
                    .background(Color.black.opacity(0.16), in: Circle())

                VStack(alignment: .leading, spacing: 2) {
                    Text("Developer JSON fallback")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text("Optional access for features Home Assistant has not described visually.")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.5))
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white.opacity(0.42))
            }
            .padding(15)
            .background(
                Color.black.opacity(0.20),
                in: RoundedRectangle(cornerRadius: 22, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }

    private var modeExplanation: String {
        switch store.draft.mode {
        case "restart":
            "Starting again stops the current run and begins a new one."
        case "queued":
            "New runs wait and execute in the order they were triggered."
        case "parallel":
            "Multiple runs can execute at the same time."
        default:
            "A new trigger is ignored while this automation is already running."
        }
    }

    private var modeMenuTitle: String {
        switch store.draft.mode {
        case "restart": "Restart current run"
        case "queued": "Queue new runs"
        case "parallel": "Run simultaneously"
        default: "Ignore new trigger"
        }
    }

    private var maximumExceededTitle: String {
        switch store.draft.maximumExceeded {
        case "silent": "Stay silent"
        case "error": "Report error"
        case "debug": "Debug log"
        default: "Show warning"
        }
    }

    private var modeSymbol: String {
        switch store.draft.mode {
        case "restart": "arrow.clockwise"
        case "queued": "text.line.first.and.arrowtriangle.forward"
        case "parallel": "arrow.trianglehead.branch"
        default: "nosign"
        }
    }

    private func blocksBinding(for group: AutomationBlockGroup) -> Binding<[AutomationBlock]> {
        Binding(
            get: {
                switch group {
                case .trigger: store.draft.triggers
                case .condition: store.draft.conditions
                case .action: store.draft.actions
                }
            },
            set: { value in
                switch group {
                case .trigger: store.draft.triggers = value
                case .condition: store.draft.conditions = value
                case .action: store.draft.actions = value
                }
            }
        )
    }

    private func blockBinding(for target: AutomationEditTarget) -> Binding<AutomationBlock> {
        Binding(
            get: {
                let blocks = blocksBinding(for: target.group).wrappedValue
                guard blocks.indices.contains(target.index) else {
                    return AutomationBlock(configuration: [:])
                }
                return blocks[target.index]
            },
            set: { block in
                var blocks = blocksBinding(for: target.group).wrappedValue
                guard blocks.indices.contains(target.index) else { return }
                blocks[target.index] = block
                blocksBinding(for: target.group).wrappedValue = blocks
            }
        )
    }

    private func moveBlock(
        group: AutomationBlockGroup,
        from source: Int,
        to destination: Int
    ) {
        var blocks = blocksBinding(for: group).wrappedValue
        guard blocks.indices.contains(source), blocks.indices.contains(destination) else { return }
        let block = blocks.remove(at: source)
        blocks.insert(block, at: destination)
        blocksBinding(for: group).wrappedValue = blocks
    }
}

private struct AutomationEditTarget: Identifiable {
    let group: AutomationBlockGroup
    let index: Int
    var id: String { "\(group.rawValue)-\(index)" }
}

private struct AutomationBlockTemplate: Identifiable {
    let id: String
    let title: String
    let symbol: String
    let block: AutomationBlock

    static func options(for group: AutomationBlockGroup) -> [AutomationBlockTemplate] {
        switch group {
        case .trigger:
            [
                option("state", "State", "switch.2", group),
                option("time", "Time", "clock", group),
                option("numeric_state", "Numeric State", "number", group),
                option("sun", "Sunrise or Sunset", "sun.max.fill", group),
                option("event", "Event", "waveform.path.ecg", group),
                option("homeassistant", "Home Assistant", "house.fill", group),
                option("zone", "Zone", "location.fill", group),
                option("template", "Visual Rule", "text.badge.checkmark", group),
                option("custom", "Advanced", "curlybraces", group)
            ]
        case .condition:
            [
                option("state", "State", "switch.2", group),
                option("numeric_state", "Numeric State", "number", group),
                option("time", "Time", "clock", group),
                option("sun", "Sun", "sun.max.fill", group),
                option("zone", "Zone", "location.fill", group),
                option("template", "Visual Rule", "text.badge.checkmark", group),
                option("and", "All Conditions", "checkmark.circle", group),
                option("or", "Any Condition", "arrow.triangle.branch", group),
                option("not", "Not", "exclamationmark.circle", group),
                option("custom", "Advanced", "curlybraces", group)
            ]
        case .action:
            [
                option("service", "Perform Action", "play.fill", group),
                option("delay", "Delay", "timer", group),
                option("if", "If / Then", "arrow.triangle.branch", group),
                option("event", "Fire Event", "waveform.path.ecg", group),
                option("choose", "Choose an Option", "list.bullet.indent", group),
                option("repeat", "Repeat Actions", "repeat", group),
                option("parallel", "Run in Parallel", "arrow.trianglehead.branch", group),
                option("wait_for_trigger", "Wait for Trigger", "hourglass.badge.plus", group),
                option("wait_template", "Wait for Rule", "hourglass", group),
                option("variables", "Set Variables", "textformat.123", group),
                option("condition", "Check a Condition", "checkmark.circle", group),
                option("stop", "Stop", "stop.fill", group),
                option("custom", "Advanced", "curlybraces", group)
            ]
        }
    }

    static func option(
        _ kind: String,
        _ title: String,
        _ symbol: String,
        _ group: AutomationBlockGroup
    ) -> AutomationBlockTemplate {
        AutomationBlockTemplate(
            id: kind,
            title: title,
            symbol: symbol,
            block: defaultBlock(kind: kind, group: group)
        )
    }

    static func defaultBlock(
        kind: String,
        group: AutomationBlockGroup
    ) -> AutomationBlock {
        let configuration: [String: HAJSONValue]
        switch (group, kind) {
        case (.trigger, "state"):
            configuration = ["trigger": .string("state")]
        case (.trigger, "time"):
            configuration = ["trigger": .string("time"), "at": .string("08:00:00")]
        case (.trigger, "numeric_state"):
            configuration = ["trigger": .string("numeric_state")]
        case (.trigger, "sun"):
            configuration = ["trigger": .string("sun"), "event": .string("sunset")]
        case (.trigger, "event"):
            configuration = ["trigger": .string("event")]
        case (.trigger, "homeassistant"):
            configuration = ["trigger": .string("homeassistant"), "event": .string("start")]
        case (.trigger, "zone"):
            configuration = ["trigger": .string("zone"), "event": .string("enter")]
        case (.trigger, "template"):
            configuration = ["trigger": .string("template"), "value_template": .string("")]
        case (.condition, "state"):
            configuration = ["condition": .string("state")]
        case (.condition, "numeric_state"):
            configuration = ["condition": .string("numeric_state")]
        case (.condition, "time"):
            configuration = ["condition": .string("time")]
        case (.condition, "sun"):
            configuration = ["condition": .string("sun"), "after": .string("sunset")]
        case (.condition, "zone"):
            configuration = ["condition": .string("zone")]
        case (.condition, "template"):
            configuration = ["condition": .string("template"), "value_template": .string("")]
        case (.condition, "and"), (.condition, "or"), (.condition, "not"):
            configuration = [
                "condition": .string(kind),
                "conditions": .array([])
            ]
        case (.action, "service"):
            configuration = ["action": .string("")]
        case (.action, "delay"):
            configuration = ["delay": .string("00:00:05")]
        case (.action, "wait_template"):
            configuration = ["wait_template": .string("")]
        case (.action, "wait_for_trigger"):
            configuration = [
                "wait_for_trigger": .array([]),
                "continue_on_timeout": .bool(true)
            ]
        case (.action, "event"):
            configuration = ["event": .string("")]
        case (.action, "if"):
            configuration = [
                "if": .array([]),
                "then": .array([]),
                "else": .array([])
            ]
        case (.action, "choose"):
            configuration = ["choose": .array([])]
        case (.action, "repeat"):
            configuration = [
                "repeat": .object([
                    "count": .number(1),
                    "sequence": .array([])
                ])
            ]
        case (.action, "parallel"):
            configuration = ["parallel": .array([])]
        case (.action, "variables"):
            configuration = ["variables": .object([:])]
        case (.action, "condition"):
            configuration = ["condition": .string("state")]
        case (.action, "stop"):
            configuration = ["stop": .string("")]
        default:
            configuration = [:]
        }
        return AutomationBlock(configuration: configuration)
    }

    static func symbol(for kind: String, group: AutomationBlockGroup) -> String {
        options(for: group).first(where: { $0.id == kind })?.symbol ?? "curlybraces"
    }
}

// MARK: - One-screen automation canvas

private enum AutomationDeveloperDestination: String, Identifiable {
    case visualOptions
    case json

    var id: String { rawValue }
}

private struct AutomationTimePickerField: View {
    let title: String
    @Binding var value: String
    var isOptional = false

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.78))

            Spacer(minLength: 8)

            if isOptional, value.isEmpty {
                Button("Set time") {
                    value = Self.formatted(Date())
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white.opacity(0.7))
            } else {
                DatePicker(
                    title,
                    selection: dateBinding,
                    displayedComponents: .hourAndMinute
                )
                .labelsHidden()
                .datePickerStyle(.compact)
                .tint(.orange)

                if isOptional {
                    Button {
                        value = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.42))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear \(title.lowercased())")
                }
            }
        }
        .padding(.horizontal, 13)
        .frame(minHeight: 48)
        .background(
            Color.white.opacity(0.055),
            in: RoundedRectangle(cornerRadius: 14)
        )
    }

    private var dateBinding: Binding<Date> {
        Binding(
            get: {
                Self.formatter.date(from: value)
                    ?? Self.shortFormatter.date(from: value)
                    ?? Date()
            },
            set: { value = Self.formatted($0) }
        )
    }

    private static func formatted(_ date: Date) -> String {
        let calendar = Calendar(identifier: .gregorian)
        let components = calendar.dateComponents([.hour, .minute], from: date)
        let normalized = calendar.date(
            bySettingHour: components.hour ?? 0,
            minute: components.minute ?? 0,
            second: 0,
            of: date
        ) ?? date
        return formatter.string(from: normalized)
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private static let shortFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
}

/// Keeps the complete automation legible while a single row opens in place.
/// Structural children use the same row recursively so `if`, `choose`, loops,
/// and parallel branches never turn into a maze of modal editors.
private struct AutomationCanvasBlockView: View {
    let group: AutomationBlockGroup
    @Binding var block: AutomationBlock
    let entities: [HAEntityChoice]
    let services: [HAServiceChoice]
    let depth: Int
    let canMoveUp: Bool
    let canMoveDown: Bool
    let onDuplicate: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onDelete: () -> Void

    @State private var isExpanded = false
    @State private var developerDestination: AutomationDeveloperDestination?

    var body: some View {
        VStack(spacing: 0) {
            header

            if isExpanded {
                Divider()
                    .overlay(Color.white.opacity(0.10))
                    .padding(.leading, 62)

                VStack(alignment: .leading, spacing: 14) {
                    Picker("Type", selection: kindBinding) {
                        ForEach(AutomationBlockTemplate.options(for: group)) { option in
                            Label(option.title, systemImage: option.symbol)
                                .tag(option.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(.white)

                    inlineField("Name", placeholder: "Optional name", key: "alias")

                    configurationContent

                }
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 16)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(
            Color.black.opacity(depth == 0 ? 0.20 : 0.14),
            in: RoundedRectangle(cornerRadius: depth == 0 ? 21 : 18, style: .continuous)
        )
        .overlay(alignment: .leading) {
            if depth > 0 {
                Capsule()
                    .fill(Color.white.opacity(0.18))
                    .frame(width: 2)
                    .padding(.vertical, 12)
                    .offset(x: -10)
            }
        }
        .opacity(isDisabled ? 0.68 : 1)
        .animation(.snappy(duration: 0.25, extraBounce: 0), value: isExpanded)
        .navigationDestination(item: $developerDestination) { destination in
            switch destination {
            case .visualOptions:
                AutomationVisualFieldsEditorView(
                    title: "Developer Options",
                    configuration: $block.configuration,
                    entities: entities
                )
            case .json:
                AutomationBlockJSONEditor(
                    group: group,
                    block: $block
                )
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: AutomationBlockTemplate.symbol(
                        for: block.kind(in: group),
                        group: group
                    ))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(
                        isDisabled
                            ? Color.white.opacity(0.34)
                            : CasaGlowDashboardView.Palette.glyphAmber
                    )
                    .frame(width: 38, height: 38)
                    .background(Color.black.opacity(0.15), in: Circle())

                    VStack(alignment: .leading, spacing: 2) {
                        Text(friendlyBlockTitle(block, group: group, services: services))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Text(
                            isDisabled
                                ? "Disabled"
                                : friendlyBlockSubtitle(
                                    block,
                                    group: group,
                                    entities: entities
                                )
                        )
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.5))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white.opacity(0.42))
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                Button {
                    block.setBool(isDisabled, for: "enabled")
                } label: {
                    Label(
                        isDisabled ? "Enable" : "Disable",
                        systemImage: isDisabled ? "checkmark.circle" : "pause.circle"
                    )
                }

                Button(action: onDuplicate) {
                    Label("Duplicate", systemImage: "plus.square.on.square")
                }

                if canMoveUp {
                    Button(action: onMoveUp) {
                        Label("Move Up", systemImage: "arrow.up")
                    }
                }
                if canMoveDown {
                    Button(action: onMoveDown) {
                        Label("Move Down", systemImage: "arrow.down")
                    }
                }

                Divider()

                Button {
                    developerDestination = .visualOptions
                } label: {
                    Label("Developer Options", systemImage: "wrench.and.screwdriver")
                }

                Button {
                    developerDestination = .json
                } label: {
                    Label("JSON Fallback", systemImage: "curlybraces")
                }

                Divider()

                Button(role: .destructive, action: onDelete) {
                    Label {
                        Text("Delete")
                            .foregroundStyle(.red)
                    } icon: {
                        Image(systemName: "trash")
                            .foregroundStyle(.red)
                    }
                }
                .tint(.red)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white.opacity(0.62))
                    .frame(width: 38, height: 38)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .tint(.primary)
            .accessibilityLabel("More options")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    @ViewBuilder
    private var configurationContent: some View {
        switch (group, block.kind(in: group)) {
        case (.trigger, "state"):
            entityLink("Entity", key: "entity_id")
            inlineField("From", placeholder: "Any previous state", key: "from")
            inlineField("To", placeholder: "Any new state", key: "to")
            inlineField("For", placeholder: "Optional duration, 00:00:00", key: "for")

        case (.trigger, "time"):
            AutomationTimePickerField(
                title: "Time",
                value: stringBinding("at", fallback: "08:00:00")
            )

        case (.trigger, "numeric_state"):
            entityLink("Entity", key: "entity_id")
            inlineField("Above", placeholder: "Optional minimum", key: "above", keyboard: .decimalPad)
            inlineField("Below", placeholder: "Optional maximum", key: "below", keyboard: .decimalPad)
            inlineField("For", placeholder: "Optional duration, 00:00:00", key: "for")

        case (.trigger, "sun"):
            inlinePicker(
                "Event",
                selection: stringBinding("event", fallback: "sunset"),
                options: [("Sunrise", "sunrise"), ("Sunset", "sunset")]
            )
            inlineField("Offset", placeholder: "Optional, for example -00:15:00", key: "offset")

        case (.trigger, "event"):
            inlineField("Event", placeholder: "Event type", key: "event_type")

        case (.trigger, "homeassistant"):
            inlinePicker(
                "Event",
                selection: stringBinding("event", fallback: "start"),
                options: [("Starts", "start"), ("Shuts down", "shutdown")]
            )

        case (.trigger, "zone"):
            entityLink("Person or tracker", key: "entity_id")
            entityLink("Zone", key: "zone", domains: ["zone"])
            inlinePicker(
                "Event",
                selection: stringBinding("event", fallback: "enter"),
                options: [("Enters", "enter"), ("Leaves", "leave")]
            )

        case (.trigger, "template"):
            AutomationVisualRuleEditor(
                title: "Starts when",
                template: stringBinding("value_template"),
                entities: entities
            )

        case (.condition, "state"):
            entityLink("Entity", key: "entity_id")
            inlineField("Must be", placeholder: "Required state", key: "state")
            inlineField("For", placeholder: "Optional duration, 00:00:00", key: "for")

        case (.condition, "numeric_state"):
            entityLink("Entity", key: "entity_id")
            inlineField("Above", placeholder: "Optional minimum", key: "above", keyboard: .decimalPad)
            inlineField("Below", placeholder: "Optional maximum", key: "below", keyboard: .decimalPad)

        case (.condition, "time"):
            AutomationTimePickerField(
                title: "After",
                value: stringBinding("after"),
                isOptional: true
            )
            AutomationTimePickerField(
                title: "Before",
                value: stringBinding("before"),
                isOptional: true
            )

        case (.condition, "sun"):
            inlinePicker(
                "After",
                selection: stringBinding("after", fallback: "sunset"),
                options: [("Sunrise", "sunrise"), ("Sunset", "sunset")]
            )
            inlinePicker(
                "Before",
                selection: stringBinding("before"),
                options: [("Not set", ""), ("Sunrise", "sunrise"), ("Sunset", "sunset")]
            )

        case (.condition, "zone"):
            entityLink("Person or tracker", key: "entity_id")
            entityLink("Zone", key: "zone", domains: ["zone"])

        case (.condition, "template"):
            AutomationVisualRuleEditor(
                title: "Only continue when",
                template: stringBinding("value_template"),
                entities: entities
            )

        case (.condition, "and"), (.condition, "or"), (.condition, "not"):
            AutomationCanvasBlockListView(
                title: block.kind(in: group) == "not"
                    ? "This must not be true"
                    : block.kind(in: group) == "or"
                        ? "Any of these"
                        : "All of these",
                group: .condition,
                values: arrayBinding("conditions"),
                entities: entities,
                services: services,
                depth: depth + 1
            )

        case (.action, "service"):
            serviceLink
            entityLink("Target", key: "entity_id", nestedUnder: "target")
            if let selectedService, !selectedService.fields.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    inlineSubheading("Options")
                    ForEach(selectedService.fields) { field in
                        serviceFieldEditor(field)
                    }
                }
            }

        case (.action, "delay"):
            inlineValueField(
                "Duration",
                placeholder: "00:00:05",
                key: "delay",
                keyboard: .numbersAndPunctuation
            )

        case (.action, "wait_template"):
            AutomationVisualRuleEditor(
                title: "Wait until",
                template: stringBinding("wait_template"),
                entities: entities
            )
            timeoutFields

        case (.action, "wait_for_trigger"):
            AutomationCanvasBlockListView(
                title: "Wait for any trigger",
                group: .trigger,
                values: arrayBinding("wait_for_trigger"),
                entities: entities,
                services: services,
                depth: depth + 1
            )
            timeoutFields

        case (.action, "event"):
            inlineField("Event", placeholder: "Event type", key: "event")

        case (.action, "stop"):
            inlineField("Reason", placeholder: "Optional explanation", key: "stop")
            inlineToggle(
                "Treat as an error",
                isOn: Binding(
                    get: { block.string("error") == "true" },
                    set: { block.setString($0 ? "true" : "", for: "error") }
                )
            )

        case (.action, "if"):
            AutomationCanvasBlockListView(
                title: "If",
                group: .condition,
                values: arrayBinding("if"),
                entities: entities,
                services: services,
                depth: depth + 1
            )
            AutomationCanvasBlockListView(
                title: "Then",
                group: .action,
                values: arrayBinding("then"),
                entities: entities,
                services: services,
                depth: depth + 1
            )
            AutomationCanvasBlockListView(
                title: "Otherwise",
                group: .action,
                values: arrayBinding("else"),
                entities: entities,
                services: services,
                depth: depth + 1
            )

        case (.action, "choose"):
            AutomationInlineChooseView(
                block: $block,
                entities: entities,
                services: services,
                depth: depth + 1
            )

        case (.action, "repeat"):
            AutomationInlineRepeatView(
                block: $block,
                entities: entities,
                services: services,
                depth: depth + 1
            )

        case (.action, "parallel"):
            AutomationInlineParallelView(
                block: $block,
                entities: entities,
                services: services,
                depth: depth + 1
            )

        case (.action, "variables"):
            AutomationInlineVariablesView(block: $block)

        case (.action, "condition"):
            AutomationCanvasBlockView(
                group: .condition,
                block: $block,
                entities: entities,
                services: services,
                depth: depth + 1,
                canMoveUp: false,
                canMoveDown: false,
                onDuplicate: {},
                onMoveUp: {},
                onMoveDown: {},
                onDelete: {}
            )

        default:
            Text("CasaGlow is preserving this integration-specific block. Open Developer options only if you need to change fields that Home Assistant has not described visually.")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.58))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var isDisabled: Bool {
        block.bool("enabled") == false
    }

    private var kindBinding: Binding<String> {
        Binding(
            get: { block.kind(in: group) },
            set: { newKind in
                let alias = block.string("alias")
                let enabled = block.bool("enabled")
                block = AutomationBlockTemplate.defaultBlock(
                    kind: newKind,
                    group: group
                )
                if let alias { block.setString(alias, for: "alias") }
                if let enabled { block.setBool(enabled, for: "enabled") }
            }
        )
    }

    private func stringBinding(
        _ key: String,
        fallback: String = ""
    ) -> Binding<String> {
        Binding(
            get: { block.string(key) ?? fallback },
            set: { block.setString($0, for: key) }
        )
    }

    private func valueStringBinding(_ key: String) -> Binding<String> {
        Binding(
            get: {
                guard let value = block.configuration[key] else { return "" }
                if case .string(let string) = value { return string }
                return displayValue(value)
            },
            set: { block.configuration[key] = inferredValue($0) }
        )
    }

    private func arrayBinding(_ key: String) -> Binding<[HAJSONValue]> {
        Binding(
            get: { block.configuration[key]?.arrayValue ?? [] },
            set: { block.configuration[key] = .array($0) }
        )
    }

    @ViewBuilder
    private func inlineField(
        _ title: String,
        placeholder: String,
        key: String,
        keyboard: UIKeyboardType = .default
    ) -> some View {
        inlineTextField(
            title,
            placeholder: placeholder,
            text: stringBinding(key),
            keyboard: keyboard
        )
    }

    @ViewBuilder
    private func inlineValueField(
        _ title: String,
        placeholder: String,
        key: String,
        keyboard: UIKeyboardType = .default
    ) -> some View {
        inlineTextField(
            title,
            placeholder: placeholder,
            text: valueStringBinding(key),
            keyboard: keyboard
        )
    }

    private func inlineTextField(
        _ title: String,
        placeholder: String,
        text: Binding<String>,
        keyboard: UIKeyboardType
    ) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.78))
            Spacer(minLength: 10)
            TextField(placeholder, text: text)
                .font(.subheadline)
                .foregroundStyle(.white)
                .multilineTextAlignment(.trailing)
                .keyboardType(keyboard)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
        .padding(.horizontal, 13)
        .frame(minHeight: 46)
        .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))
    }

    private func inlinePicker(
        _ title: String,
        selection: Binding<String>,
        options: [(String, String)]
    ) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.78))
            Spacer()
            Picker(title, selection: selection) {
                ForEach(options, id: \.1) { label, value in
                    Text(label).tag(value)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .tint(.white)
        }
        .padding(.horizontal, 13)
        .frame(minHeight: 46)
        .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))
    }

    private func inlineToggle(
        _ title: String,
        isOn: Binding<Bool>
    ) -> some View {
        Toggle(title, isOn: isOn)
            .font(.subheadline)
            .foregroundStyle(.white.opacity(0.78))
            .tint(.orange)
            .padding(.horizontal, 13)
            .frame(minHeight: 46)
            .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder
    private func entityLink(
        _ title: String,
        key: String,
        nestedUnder parent: String? = nil,
        domains: Set<String>? = nil
    ) -> some View {
        let selectedID = parent.map { block.nestedString($0, key) } ?? block.string(key)
        NavigationLink {
            EntitySelectionView(
                entities: domains.map { allowed in
                    entities.filter { allowed.contains($0.domain) }
                } ?? entities,
                selectedID: selectedID
            ) { selected in
                if let parent {
                    block.setNestedString(
                        selected.id,
                        firstKey: parent,
                        secondKey: key
                    )
                } else {
                    block.setString(selected.id, for: key)
                }
            }
        } label: {
            inlineNavigationRow(
                title: title,
                subtitle: entityName(for: selectedID),
                symbol: "square.grid.2x2"
            )
        }
        .buttonStyle(.plain)
    }

    private var serviceLink: some View {
        NavigationLink {
            ServiceSelectionView(
                services: services,
                selectedID: block.string("action") ?? block.string("service")
            ) { selected in
                block.configuration.removeValue(forKey: "service")
                block.setString(selected.id, for: "action")
            }
        } label: {
            inlineNavigationRow(
                title: "Action",
                subtitle: serviceDisplayName,
                symbol: "play.fill"
            )
        }
        .buttonStyle(.plain)
    }

    private func inlineNavigationRow(
        title: String,
        subtitle: String,
        symbol: String
    ) -> some View {
        HStack(spacing: 11) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.62))
                .frame(width: 24)
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.78))
            Spacer(minLength: 8)
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.54))
                .lineLimit(1)
                .truncationMode(.tail)
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.white.opacity(0.32))
        }
        .padding(.horizontal, 13)
        .frame(minHeight: 46)
        .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))
    }

    private func inlineSubheading(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.caption2.weight(.bold))
            .tracking(0.5)
            .foregroundStyle(.white.opacity(0.42))
    }

    private var timeoutFields: some View {
        VStack(spacing: 10) {
            inlineValueField(
                "Timeout",
                placeholder: "Optional, 00:00:00",
                key: "timeout",
                keyboard: .numbersAndPunctuation
            )
            inlineToggle(
                "Continue after timeout",
                isOn: Binding(
                    get: {
                        guard case .bool(let value) =
                            block.configuration["continue_on_timeout"]
                        else { return true }
                        return value
                    },
                    set: {
                        block.configuration["continue_on_timeout"] = .bool($0)
                    }
                )
            )
        }
    }

    private func entityName(for id: String?) -> String {
        guard let id, !id.isEmpty else { return "Choose" }
        return entities.first(where: { $0.id == id })?.name ?? id
    }

    private var serviceDisplayName: String {
        let id = block.string("action") ?? block.string("service")
        guard let id, !id.isEmpty else { return "Choose" }
        return services.first(where: { $0.id == id })?.name ?? id
    }

    private var selectedService: HAServiceChoice? {
        let id = block.string("action") ?? block.string("service")
        return services.first(where: { $0.id == id })
    }

    @ViewBuilder
    private func serviceFieldEditor(_ field: HAServiceFieldChoice) -> some View {
        switch field.kind {
        case .boolean:
            inlineToggle(
                field.name,
                isOn: Binding(
                    get: {
                        guard case .bool(let value) =
                            block.nestedValue("data", field.id)
                        else { return false }
                        return value
                    },
                    set: {
                        block.setNestedValue(
                            .bool($0),
                            firstKey: "data",
                            secondKey: field.id
                        )
                    }
                )
            )
        case .select(let options):
            inlinePicker(
                field.name,
                selection: serviceFieldTextBinding(field),
                options: (field.required ? [] : [("Not set", "")])
                    + options.map {
                        (
                            $0.replacingOccurrences(of: "_", with: " ").capitalized,
                            $0
                        )
                    }
            )
        case .entity:
            NavigationLink {
                EntitySelectionView(
                    entities: entities,
                    selectedID: serviceFieldString(field)
                ) { selected in
                    block.setNestedValue(
                        .string(selected.id),
                        firstKey: "data",
                        secondKey: field.id
                    )
                }
            } label: {
                inlineNavigationRow(
                    title: field.name,
                    subtitle: entityName(for: serviceFieldString(field)),
                    symbol: "square.grid.2x2"
                )
            }
            .buttonStyle(.plain)
        case .number:
            inlineTextField(
                field.name,
                placeholder: field.required ? "Required" : "Optional",
                text: serviceFieldTextBinding(field),
                keyboard: .decimalPad
            )
        case .text:
            inlineTextField(
                field.name,
                placeholder: field.required ? "Required" : "Optional",
                text: serviceFieldTextBinding(field),
                keyboard: .default
            )
        }
    }

    private func serviceFieldString(_ field: HAServiceFieldChoice) -> String? {
        guard let value = block.nestedValue("data", field.id) else { return nil }
        return displayValue(value)
    }

    private func serviceFieldTextBinding(
        _ field: HAServiceFieldChoice
    ) -> Binding<String> {
        Binding(
            get: { serviceFieldString(field) ?? "" },
            set: { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    block.setNestedValue(
                        nil,
                        firstKey: "data",
                        secondKey: field.id
                    )
                    return
                }
                let value: HAJSONValue
                if field.kind == .number, let number = Double(trimmed) {
                    value = .number(number)
                } else {
                    value = .string(trimmed)
                }
                block.setNestedValue(
                    value,
                    firstKey: "data",
                    secondKey: field.id
                )
            }
        )
    }
}

private struct AutomationCanvasBlockListView: View {
    let title: String
    let group: AutomationBlockGroup
    @Binding var values: [HAJSONValue]
    let entities: [HAEntityChoice]
    let services: [HAServiceChoice]
    let depth: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title.uppercased())
                .font(.caption2.weight(.bold))
                .tracking(0.6)
                .foregroundStyle(.white.opacity(0.46))

            ForEach(values.indices, id: \.self) { index in
                AnyView(
                    AutomationCanvasBlockView(
                        group: group,
                        block: blockBinding(at: index),
                        entities: entities,
                        services: services,
                        depth: depth,
                        canMoveUp: index > 0,
                        canMoveDown: index + 1 < values.count,
                        onDuplicate: { duplicate(at: index) },
                        onMoveUp: { move(from: index, to: index - 1) },
                        onMoveDown: { move(from: index, to: index + 1) },
                        onDelete: {
                            guard values.indices.contains(index) else { return }
                            values.remove(at: index)
                        }
                    )
                )
                .padding(.leading, 10)
            }

            Menu {
                ForEach(AutomationBlockTemplate.options(for: group)) { option in
                    Button {
                        values.append(.object(option.block.configuration))
                    } label: {
                        Label(option.title, systemImage: option.symbol)
                    }
                }
            } label: {
                Label(group.singularTitle, systemImage: "plus")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity)
                    .frame(height: 38)
                    .background(
                        Color.white.opacity(0.055),
                        in: RoundedRectangle(cornerRadius: 13)
                    )
            }
            .buttonStyle(.plain)
            .tint(.primary)
            .padding(.leading, 10)
        }
    }

    private func block(at index: Int) -> AutomationBlock {
        guard values.indices.contains(index) else {
            return AutomationBlockTemplate.defaultBlock(kind: "custom", group: group)
        }
        switch values[index] {
        case .object(let object):
            return AutomationBlock(configuration: object)
        case .string(let template) where group == .condition:
            return AutomationBlock(configuration: [
                "condition": .string("template"),
                "value_template": .string(template)
            ])
        default:
            return AutomationBlock(configuration: ["value": values[index]])
        }
    }

    private func blockBinding(at index: Int) -> Binding<AutomationBlock> {
        Binding(
            get: { block(at: index) },
            set: { updated in
                guard values.indices.contains(index) else { return }
                values[index] = .object(updated.configuration)
            }
        )
    }

    private func duplicate(at index: Int) {
        guard values.indices.contains(index) else { return }
        values.insert(values[index], at: index + 1)
    }

    private func move(from source: Int, to destination: Int) {
        guard values.indices.contains(source), values.indices.contains(destination) else {
            return
        }
        let value = values.remove(at: source)
        values.insert(value, at: destination)
    }
}

private struct AutomationVisualRuleEditor: View {
    private enum Comparison: String, CaseIterable, Identifiable {
        case equals
        case notEquals
        case above
        case below

        var id: Self { self }
        var title: String {
            switch self {
            case .equals: "is"
            case .notEquals: "is not"
            case .above: "is above"
            case .below: "is below"
            }
        }
    }

    let title: String
    @Binding var template: String
    let entities: [HAEntityChoice]

    @State private var entityID = ""
    @State private var comparison: Comparison = .equals
    @State private var expectedValue = ""
    @State private var hasLoaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased())
                .font(.caption2.weight(.bold))
                .tracking(0.6)
                .foregroundStyle(.white.opacity(0.46))

            NavigationLink {
                EntitySelectionView(
                    entities: entities,
                    selectedID: entityID.isEmpty ? nil : entityID
                ) { selected in
                    entityID = selected.id
                    writeRule()
                }
            } label: {
                HStack(spacing: 11) {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.62))
                        .frame(width: 24)
                    Text("Entity")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.78))
                    Spacer()
                    Text(entityName)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.54))
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white.opacity(0.32))
                }
                .padding(.horizontal, 13)
                .frame(minHeight: 46)
                .background(
                    Color.white.opacity(0.055),
                    in: RoundedRectangle(cornerRadius: 14)
                )
            }
            .buttonStyle(.plain)

            HStack(spacing: 12) {
                Text("Comparison")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.78))
                Spacer()
                Picker("Comparison", selection: $comparison) {
                    ForEach(Comparison.allCases) { comparison in
                        Text(comparison.title).tag(comparison)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .tint(.white)
                .onChange(of: comparison) { _, _ in writeRule() }
            }
            .padding(.horizontal, 13)
            .frame(minHeight: 46)
            .background(
                Color.white.opacity(0.055),
                in: RoundedRectangle(cornerRadius: 14)
            )

            HStack(spacing: 12) {
                Text("Value")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.78))
                Spacer()
                TextField("Required value", text: $expectedValue)
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: expectedValue) { _, _ in writeRule() }
            }
            .padding(.horizontal, 13)
            .frame(minHeight: 46)
            .background(
                Color.white.opacity(0.055),
                in: RoundedRectangle(cornerRadius: 14)
            )

            if isCustomTemplate {
                Label(
                    "This existing custom rule is preserved. Replace the fields above to convert it into a visual rule, or use JSON fallback to edit its source.",
                    systemImage: "checkmark.shield"
                )
                .font(.caption)
                .foregroundStyle(.white.opacity(0.58))
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task {
            guard !hasLoaded else { return }
            hasLoaded = true
            loadRule()
        }
    }

    private var entityName: String {
        guard !entityID.isEmpty else { return "Choose" }
        return entities.first(where: { $0.id == entityID })?.name ?? entityID
    }

    private var isCustomTemplate: Bool {
        !template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && parseRule(template) == nil
    }

    private func loadRule() {
        guard let parsed = parseRule(template) else { return }
        entityID = parsed.entity
        comparison = parsed.comparison
        expectedValue = parsed.value
    }

    private func writeRule() {
        guard hasLoaded, !entityID.isEmpty, !expectedValue.isEmpty else { return }
        let escapedEntity = entityID.replacingOccurrences(of: "'", with: "\\'")
        let escapedValue = expectedValue.replacingOccurrences(of: "'", with: "\\'")
        switch comparison {
        case .equals:
            template = "{{ is_state('\(escapedEntity)', '\(escapedValue)') }}"
        case .notEquals:
            template = "{{ not is_state('\(escapedEntity)', '\(escapedValue)') }}"
        case .above:
            template = "{{ states('\(escapedEntity)') | float(0) > \(escapedValue) }}"
        case .below:
            template = "{{ states('\(escapedEntity)') | float(0) < \(escapedValue) }}"
        }
    }

    private func parseRule(
        _ source: String
    ) -> (entity: String, comparison: Comparison, value: String)? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let statePatterns: [(String, Comparison)] = [
            (#"\{\{\s*is_state\('([^']+)',\s*'([^']*)'\)\s*\}\}"#, .equals),
            (#"\{\{\s*not\s+is_state\('([^']+)',\s*'([^']*)'\)\s*\}\}"#, .notEquals)
        ]
        for (pattern, comparison) in statePatterns {
            if let values = captures(pattern, in: trimmed), values.count == 2 {
                return (values[0], comparison, values[1])
            }
        }

        let numericPatterns: [(String, Comparison)] = [
            (
                #"\{\{\s*states\('([^']+)'\)\s*\|\s*float\(0\)\s*>\s*([^}]+?)\s*\}\}"#,
                .above
            ),
            (
                #"\{\{\s*states\('([^']+)'\)\s*\|\s*float\(0\)\s*<\s*([^}]+?)\s*\}\}"#,
                .below
            )
        ]
        for (pattern, comparison) in numericPatterns {
            if let values = captures(pattern, in: trimmed), values.count == 2 {
                return (
                    values[0],
                    comparison,
                    values[1].trimmingCharacters(in: .whitespaces)
                )
            }
        }
        return nil
    }

    private func captures(_ pattern: String, in text: String) -> [String]? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(
                in: text,
                range: NSRange(text.startIndex..., in: text)
              )
        else { return nil }
        return (1..<match.numberOfRanges).compactMap { index in
            guard let range = Range(match.range(at: index), in: text) else { return nil }
            return String(text[range])
        }
    }
}

private struct AutomationInlineChooseView: View {
    @Binding var block: AutomationBlock
    let entities: [HAEntityChoice]
    let services: [HAServiceChoice]
    let depth: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("FIRST MATCHING OPTION RUNS")
                .font(.caption2.weight(.bold))
                .tracking(0.6)
                .foregroundStyle(.white.opacity(0.46))

            ForEach(choices.indices, id: \.self) { index in
                AutomationInlineChoiceBranchView(
                    ordinal: index + 1,
                    branch: choiceBinding(at: index),
                    entities: entities,
                    services: services,
                    depth: depth,
                    onDelete: {
                        var updated = choices
                        guard updated.indices.contains(index) else { return }
                        updated.remove(at: index)
                        choices = updated
                    }
                )
            }

            Button {
                var updated = choices
                updated.append(.object([
                    "conditions": .array([]),
                    "sequence": .array([])
                ]))
                choices = updated
            } label: {
                Label("Add option", systemImage: "plus")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.72))
                    .frame(maxWidth: .infinity)
                    .frame(height: 38)
                    .background(
                        Color.white.opacity(0.055),
                        in: RoundedRectangle(cornerRadius: 13)
                    )
            }
            .buttonStyle(.plain)

            AutomationCanvasBlockListView(
                title: "Otherwise",
                group: .action,
                values: defaultActionsBinding,
                entities: entities,
                services: services,
                depth: depth
            )
        }
    }

    private var choices: [HAJSONValue] {
        get { block.configuration["choose"]?.arrayValue ?? [] }
        nonmutating set { block.configuration["choose"] = .array(newValue) }
    }

    private var defaultActionsBinding: Binding<[HAJSONValue]> {
        Binding(
            get: { block.configuration["default"]?.arrayValue ?? [] },
            set: { block.configuration["default"] = .array($0) }
        )
    }

    private func choiceBinding(at index: Int) -> Binding<[String: HAJSONValue]> {
        Binding(
            get: {
                guard choices.indices.contains(index) else { return [:] }
                return choices[index].objectValue ?? [:]
            },
            set: { updatedBranch in
                var updated = choices
                guard updated.indices.contains(index) else { return }
                updated[index] = .object(updatedBranch)
                choices = updated
            }
        )
    }
}

private struct AutomationInlineChoiceBranchView: View {
    let ordinal: Int
    @Binding var branch: [String: HAJSONValue]
    let entities: [HAEntityChoice]
    let services: [HAServiceChoice]
    let depth: Int
    let onDelete: () -> Void

    @State private var isExpanded = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    isExpanded.toggle()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.62))
                        Text(branchTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white.opacity(0.38))
                            .rotationEffect(.degrees(isExpanded ? 180 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.red)
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Delete option")
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 46)

            if isExpanded {
                Divider().overlay(Color.white.opacity(0.08))
                VStack(spacing: 12) {
                    HStack(spacing: 10) {
                        Text("Name")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.74))
                        Spacer()
                        TextField("Option \(ordinal)", text: aliasBinding)
                            .font(.subheadline)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.trailing)
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(
                        Color.white.opacity(0.045),
                        in: RoundedRectangle(cornerRadius: 13)
                    )

                    AutomationCanvasBlockListView(
                        title: "When",
                        group: .condition,
                        values: arrayBinding("conditions"),
                        entities: entities,
                        services: services,
                        depth: depth + 1
                    )

                    AutomationCanvasBlockListView(
                        title: "Run",
                        group: .action,
                        values: arrayBinding("sequence"),
                        entities: entities,
                        services: services,
                        depth: depth + 1
                    )
                }
                .padding(12)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(
            Color.white.opacity(0.045),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .animation(.snappy(duration: 0.23, extraBounce: 0), value: isExpanded)
    }

    private var branchTitle: String {
        guard case .string(let alias) = branch["alias"], !alias.isEmpty else {
            return "Option \(ordinal)"
        }
        return alias
    }

    private var aliasBinding: Binding<String> {
        Binding(
            get: {
                guard case .string(let alias) = branch["alias"] else { return "" }
                return alias
            },
            set: { value in
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    branch.removeValue(forKey: "alias")
                } else {
                    branch["alias"] = .string(trimmed)
                }
            }
        )
    }

    private func arrayBinding(_ key: String) -> Binding<[HAJSONValue]> {
        Binding(
            get: { branch[key]?.arrayValue ?? [] },
            set: { branch[key] = .array($0) }
        )
    }
}

private struct AutomationInlineRepeatView: View {
    private enum Mode: String, CaseIterable, Identifiable {
        case count
        case whileConditions
        case untilConditions
        case forEach

        var id: Self { self }
        var title: String {
            switch self {
            case .count: "A number of times"
            case .whileConditions: "While"
            case .untilConditions: "Until"
            case .forEach: "For each item"
            }
        }
    }

    @Binding var block: AutomationBlock
    let entities: [HAEntityChoice]
    let services: [HAServiceChoice]
    let depth: Int

    @State private var newItem = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Repeat")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.78))
                Spacer()
                Picker("Repeat", selection: modeBinding) {
                    ForEach(Mode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .tint(.white)
            }
            .padding(.horizontal, 13)
            .frame(minHeight: 46)
            .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))

            switch mode {
            case .count:
                HStack {
                    Text("Times")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.78))
                    Spacer()
                    TextField("1", text: repeatTextBinding("count"))
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.trailing)
                        .keyboardType(.numberPad)
                }
                .padding(.horizontal, 13)
                .frame(minHeight: 46)
                .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))

            case .whileConditions:
                AutomationCanvasBlockListView(
                    title: "While",
                    group: .condition,
                    values: repeatArrayBinding("while"),
                    entities: entities,
                    services: services,
                    depth: depth
                )

            case .untilConditions:
                AutomationCanvasBlockListView(
                    title: "Until",
                    group: .condition,
                    values: repeatArrayBinding("until"),
                    entities: entities,
                    services: services,
                    depth: depth
                )

            case .forEach:
                VStack(alignment: .leading, spacing: 8) {
                    Text("ITEMS")
                        .font(.caption2.weight(.bold))
                        .tracking(0.6)
                        .foregroundStyle(.white.opacity(0.46))
                    ForEach(repeatArray("for_each").indices, id: \.self) { index in
                        HStack(spacing: 10) {
                            TextField("Item", text: itemBinding(at: index))
                                .font(.subheadline)
                                .foregroundStyle(.white)
                            Button(role: .destructive) {
                                var updated = repeatArray("for_each")
                                guard updated.indices.contains(index) else { return }
                                updated.remove(at: index)
                                repeatArrayBinding("for_each").wrappedValue = updated
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundStyle(.red)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 13)
                        .frame(minHeight: 44)
                        .background(
                            Color.white.opacity(0.055),
                            in: RoundedRectangle(cornerRadius: 13)
                        )
                    }
                    HStack {
                        TextField("New item", text: $newItem)
                            .font(.subheadline)
                            .foregroundStyle(.white)
                        Button {
                            let trimmed = newItem.trimmingCharacters(
                                in: .whitespacesAndNewlines
                            )
                            guard !trimmed.isEmpty else { return }
                            var updated = repeatArray("for_each")
                            updated.append(inferredValue(trimmed))
                            repeatArrayBinding("for_each").wrappedValue = updated
                            newItem = ""
                        } label: {
                            Image(systemName: "plus.circle.fill")
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 13)
                    .frame(minHeight: 44)
                    .background(
                        Color.white.opacity(0.055),
                        in: RoundedRectangle(cornerRadius: 13)
                    )
                }
            }

            AutomationCanvasBlockListView(
                title: "Run",
                group: .action,
                values: repeatArrayBinding("sequence"),
                entities: entities,
                services: services,
                depth: depth
            )
        }
    }

    private var repeatObject: [String: HAJSONValue] {
        get { block.configuration["repeat"]?.objectValue ?? [:] }
        nonmutating set { block.configuration["repeat"] = .object(newValue) }
    }

    private var mode: Mode {
        if repeatObject["while"] != nil { return .whileConditions }
        if repeatObject["until"] != nil { return .untilConditions }
        if repeatObject["for_each"] != nil { return .forEach }
        return .count
    }

    private var modeBinding: Binding<Mode> {
        Binding(
            get: { mode },
            set: { newMode in
                let sequence = repeatObject["sequence"] ?? .array([])
                var replacement: [String: HAJSONValue] = ["sequence": sequence]
                switch newMode {
                case .count: replacement["count"] = .number(1)
                case .whileConditions: replacement["while"] = .array([])
                case .untilConditions: replacement["until"] = .array([])
                case .forEach: replacement["for_each"] = .array([])
                }
                repeatObject = replacement
            }
        )
    }

    private func repeatArray(_ key: String) -> [HAJSONValue] {
        repeatObject[key]?.arrayValue ?? []
    }

    private func repeatArrayBinding(_ key: String) -> Binding<[HAJSONValue]> {
        Binding(
            get: { repeatArray(key) },
            set: { values in
                var updated = repeatObject
                updated[key] = .array(values)
                repeatObject = updated
            }
        )
    }

    private func repeatTextBinding(_ key: String) -> Binding<String> {
        Binding(
            get: {
                switch repeatObject[key] {
                case .number(let value): String(Int(value))
                case .string(let value): value
                default: ""
                }
            },
            set: { value in
                var updated = repeatObject
                updated[key] = Double(value).map(HAJSONValue.number) ?? .string(value)
                repeatObject = updated
            }
        )
    }

    private func itemBinding(at index: Int) -> Binding<String> {
        Binding(
            get: {
                let items = repeatArray("for_each")
                guard items.indices.contains(index) else { return "" }
                return displayValue(items[index])
            },
            set: { value in
                var items = repeatArray("for_each")
                guard items.indices.contains(index) else { return }
                items[index] = inferredValue(value)
                repeatArrayBinding("for_each").wrappedValue = items
            }
        )
    }
}

private struct AutomationInlineParallelView: View {
    @Binding var block: AutomationBlock
    let entities: [HAEntityChoice]
    let services: [HAServiceChoice]
    let depth: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("ALL BRANCHES START TOGETHER")
                .font(.caption2.weight(.bold))
                .tracking(0.6)
                .foregroundStyle(.white.opacity(0.46))

            ForEach(branches.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Branch \(index + 1)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                        Spacer()
                        Button(role: .destructive) {
                            var updated = branches
                            guard updated.indices.contains(index) else { return }
                            updated.remove(at: index)
                            branches = updated
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.red)
                                .frame(width: 34, height: 34)
                        }
                        .buttonStyle(.plain)
                    }

                    AutomationCanvasBlockListView(
                        title: "Run",
                        group: .action,
                        values: branchSequenceBinding(at: index),
                        entities: entities,
                        services: services,
                        depth: depth
                    )
                }
                .padding(12)
                .background(
                    Color.white.opacity(0.045),
                    in: RoundedRectangle(cornerRadius: 16)
                )
            }

            Button {
                var updated = branches
                updated.append(.object(["sequence": .array([])]))
                branches = updated
            } label: {
                Label("Add branch", systemImage: "plus")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.72))
                    .frame(maxWidth: .infinity)
                    .frame(height: 38)
                    .background(
                        Color.white.opacity(0.055),
                        in: RoundedRectangle(cornerRadius: 13)
                    )
            }
            .buttonStyle(.plain)
        }
    }

    private var branches: [HAJSONValue] {
        get { block.configuration["parallel"]?.arrayValue ?? [] }
        nonmutating set { block.configuration["parallel"] = .array(newValue) }
    }

    private func branchSequence(at index: Int) -> [HAJSONValue] {
        guard branches.indices.contains(index) else { return [] }
        let value = branches[index]
        if let object = value.objectValue,
           let sequence = object["sequence"]?.arrayValue {
            return sequence
        }
        return value.arrayValue ?? []
    }

    private func branchSequenceBinding(at index: Int) -> Binding<[HAJSONValue]> {
        Binding(
            get: { branchSequence(at: index) },
            set: { sequence in
                var updated = branches
                guard updated.indices.contains(index) else { return }
                var object = updated[index].objectValue ?? [:]
                object["sequence"] = .array(sequence)
                updated[index] = .object(object)
                branches = updated
            }
        )
    }
}

private struct AutomationInlineVariablesView: View {
    @Binding var block: AutomationBlock
    @State private var newName = ""
    @State private var newValue = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("VALUES")
                .font(.caption2.weight(.bold))
                .tracking(0.6)
                .foregroundStyle(.white.opacity(0.46))

            ForEach(variableKeys, id: \.self) { key in
                HStack(spacing: 10) {
                    Text(friendlyKey(key))
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.76))
                    Spacer(minLength: 8)
                    TextField("Value", text: valueBinding(for: key))
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.trailing)
                    Button(role: .destructive) {
                        var updated = variables
                        updated.removeValue(forKey: key)
                        variables = updated
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 13)
                .frame(minHeight: 44)
                .background(
                    Color.white.opacity(0.055),
                    in: RoundedRectangle(cornerRadius: 13)
                )
            }

            HStack(spacing: 8) {
                TextField("Name", text: $newName)
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Value", text: $newValue)
                    .font(.subheadline)
                    .foregroundStyle(.white)
                Button {
                    let key = normalizedVariableName(newName)
                    guard !key.isEmpty else { return }
                    var updated = variables
                    updated[key] = inferredValue(newValue)
                    variables = updated
                    newName = ""
                    newValue = ""
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .disabled(normalizedVariableName(newName).isEmpty)
            }
            .padding(.horizontal, 13)
            .frame(minHeight: 44)
            .background(
                Color.white.opacity(0.055),
                in: RoundedRectangle(cornerRadius: 13)
            )
        }
    }

    private var variables: [String: HAJSONValue] {
        get { block.configuration["variables"]?.objectValue ?? [:] }
        nonmutating set { block.configuration["variables"] = .object(newValue) }
    }

    private var variableKeys: [String] {
        variables.keys.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
    }

    private func valueBinding(for key: String) -> Binding<String> {
        Binding(
            get: { displayValue(variables[key]) },
            set: { value in
                var updated = variables
                updated[key] = inferredValue(value)
                variables = updated
            }
        )
    }
}

private struct AutomationBlockEditorView: View {
    let group: AutomationBlockGroup
    @Binding var block: AutomationBlock
    let entities: [HAEntityChoice]
    let services: [HAServiceChoice]

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Type", selection: kindBinding) {
                        ForEach(AutomationBlockTemplate.options(for: group)) { option in
                            Label(option.title, systemImage: option.symbol)
                                .tag(option.id)
                        }
                    }
                    .tint(.primary)

                    TextField("Optional name", text: stringBinding("alias"))

                    Toggle(
                        "Enabled",
                        isOn: Binding(
                            get: { block.bool("enabled") != false },
                            set: { block.setBool($0, for: "enabled") }
                        )
                    )
                }

                commonConfiguration

                Section {
                    NavigationLink {
                        AutomationVisualFieldsEditorView(
                            title: "All Options",
                            configuration: $block.configuration,
                            entities: entities
                        )
                    } label: {
                        Label("All Visual Options", systemImage: "slider.horizontal.3")
                    }

                    NavigationLink {
                        AutomationBlockJSONEditor(
                            group: group,
                            block: $block
                        )
                    } label: {
                        Label("Developer JSON", systemImage: "curlybraces")
                    }
                } footer: {
                    Text("Every saved field is available through visual controls. JSON is an optional developer escape hatch.")
                }
            }
            .scrollContentBackground(.hidden)
            .background(editorBackground)
            .navigationTitle(group.singularTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "checkmark")
                            .font(.system(size: 17, weight: .bold))
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.orange)
                    .accessibilityLabel("Done")
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var commonConfiguration: some View {
        switch (group, block.kind(in: group)) {
        case (.trigger, "state"):
            Section("State trigger") {
                entityNavigation(title: "Entity", key: "entity_id")
                TextField("From (optional)", text: stringBinding("from"))
                TextField("To (optional)", text: stringBinding("to"))
                TextField("For (optional, 00:00:00)", text: stringBinding("for"))
            }
        case (.trigger, "time"):
            Section("Time trigger") {
                TextField("Time (HH:MM:SS)", text: stringBinding("at"))
                    .keyboardType(.numbersAndPunctuation)
            }
        case (.trigger, "numeric_state"):
            Section("Numeric trigger") {
                entityNavigation(title: "Entity", key: "entity_id")
                TextField("Above (optional)", text: stringBinding("above"))
                    .keyboardType(.decimalPad)
                TextField("Below (optional)", text: stringBinding("below"))
                    .keyboardType(.decimalPad)
                TextField("For (optional, 00:00:00)", text: stringBinding("for"))
            }
        case (.trigger, "sun"):
            Section("Sun trigger") {
                Picker("Event", selection: stringBinding("event", fallback: "sunset")) {
                    Text("Sunrise").tag("sunrise")
                    Text("Sunset").tag("sunset")
                }
                TextField("Offset (optional)", text: stringBinding("offset"))
            }
        case (.trigger, "event"):
            Section("Event trigger") {
                TextField("Event type", text: stringBinding("event_type"))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
        case (.trigger, "homeassistant"):
            Section("Home Assistant trigger") {
                Picker("Event", selection: stringBinding("event", fallback: "start")) {
                    Text("Starts").tag("start")
                    Text("Shuts down").tag("shutdown")
                }
            }
        case (.trigger, "zone"):
            Section("Zone trigger") {
                entityNavigation(title: "Person or tracker", key: "entity_id")
                entityNavigation(title: "Zone", key: "zone", domains: ["zone"])
                Picker("Event", selection: stringBinding("event", fallback: "enter")) {
                    Text("Enters").tag("enter")
                    Text("Leaves").tag("leave")
                }
            }
        case (.trigger, "template"):
            templateSection(title: "Template trigger", key: "value_template")

        case (.condition, "state"):
            Section("State condition") {
                entityNavigation(title: "Entity", key: "entity_id")
                TextField("Required state", text: stringBinding("state"))
                TextField("For (optional, 00:00:00)", text: stringBinding("for"))
            }
        case (.condition, "numeric_state"):
            Section("Numeric condition") {
                entityNavigation(title: "Entity", key: "entity_id")
                TextField("Above (optional)", text: stringBinding("above"))
                    .keyboardType(.decimalPad)
                TextField("Below (optional)", text: stringBinding("below"))
                    .keyboardType(.decimalPad)
            }
        case (.condition, "time"):
            Section("Time condition") {
                TextField("After (optional)", text: stringBinding("after"))
                    .keyboardType(.numbersAndPunctuation)
                TextField("Before (optional)", text: stringBinding("before"))
                    .keyboardType(.numbersAndPunctuation)
            }
        case (.condition, "sun"):
            Section("Sun condition") {
                Picker("After", selection: stringBinding("after", fallback: "sunset")) {
                    Text("Sunrise").tag("sunrise")
                    Text("Sunset").tag("sunset")
                }
                Picker("Before", selection: stringBinding("before", fallback: "")) {
                    Text("Not set").tag("")
                    Text("Sunrise").tag("sunrise")
                    Text("Sunset").tag("sunset")
                }
            }
        case (.condition, "zone"):
            Section("Zone condition") {
                entityNavigation(title: "Person or tracker", key: "entity_id")
                entityNavigation(title: "Zone", key: "zone", domains: ["zone"])
            }
        case (.condition, "template"):
            templateSection(title: "Template condition", key: "value_template")
        case (.condition, "and"), (.condition, "or"), (.condition, "not"):
            Section("Logic") {
                NavigationLink {
                    NestedAutomationBlockListView(
                        title: block.kind(in: group) == "not"
                            ? "Condition to Invert"
                            : "Conditions",
                        group: .condition,
                        values: arrayBinding("conditions"),
                        entities: entities,
                        services: services
                    )
                } label: {
                    selectionRow(
                        title: block.kind(in: group) == "not"
                            ? "Condition"
                            : "Conditions",
                        value: countDescription(
                            arrayBinding("conditions").wrappedValue.count,
                            singular: "condition"
                        )
                    )
                }
            }

        case (.action, "service"):
            Section("Perform action") {
                NavigationLink {
                    ServiceSelectionView(
                        services: services,
                        selectedID: block.string("action") ?? block.string("service")
                    ) { selected in
                        block.configuration.removeValue(forKey: "service")
                        block.setString(selected.id, for: "action")
                    }
                } label: {
                    selectionRow(
                        title: "Action",
                        value: serviceDisplayName
                    )
                }
                NavigationLink {
                    EntitySelectionView(
                        entities: entities,
                        selectedID: block.nestedString("target", "entity_id")
                    ) { selected in
                        block.setNestedString(
                            selected.id,
                            firstKey: "target",
                            secondKey: "entity_id"
                        )
                    }
                } label: {
                    selectionRow(
                        title: "Target",
                        value: entityName(
                            for: block.nestedString("target", "entity_id")
                        )
                    )
                }
            }

            if let selectedService, !selectedService.fields.isEmpty {
                Section {
                    ForEach(selectedService.fields) { field in
                        serviceFieldEditor(field)
                    }
                } header: {
                    Text("Options")
                } footer: {
                    Text("These options come directly from Home Assistant for \(selectedService.id).")
                }
            }
        case (.action, "delay"):
            Section("Delay") {
                TextField(
                    "Duration (00:00:00)",
                    text: valueStringBinding("delay")
                )
                .keyboardType(.numbersAndPunctuation)
            }
        case (.action, "wait_template"):
            templateSection(title: "Wait for template", key: "wait_template")
            timeoutSection
        case (.action, "wait_for_trigger"):
            Section("Wait") {
                NavigationLink {
                    NestedAutomationBlockListView(
                        title: "Triggers",
                        group: .trigger,
                        values: arrayBinding("wait_for_trigger"),
                        entities: entities,
                        services: services
                    )
                } label: {
                    selectionRow(
                        title: "Triggers",
                        value: countDescription(
                            arrayBinding("wait_for_trigger").wrappedValue.count,
                            singular: "trigger"
                        )
                    )
                }
            }
            timeoutSection
        case (.action, "event"):
            Section("Fire event") {
                TextField("Event type", text: stringBinding("event"))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
        case (.action, "stop"):
            Section("Stop automation") {
                TextField("Reason (optional)", text: stringBinding("stop"))
                Toggle(
                    "Treat as an error",
                    isOn: Binding(
                        get: { block.string("error") == "true" },
                        set: { block.setString($0 ? "true" : "", for: "error") }
                    )
                )
            }
        case (.action, "if"):
            Section("Conditional Action") {
                NavigationLink {
                    NestedAutomationBlockListView(
                        title: "If",
                        group: .condition,
                        values: arrayBinding("if"),
                        entities: entities,
                        services: services
                    )
                } label: {
                    selectionRow(
                        title: "If",
                        value: countDescription(
                            arrayBinding("if").wrappedValue.count,
                            singular: "condition"
                        )
                    )
                }

                NavigationLink {
                    NestedAutomationBlockListView(
                        title: "Then",
                        group: .action,
                        values: arrayBinding("then"),
                        entities: entities,
                        services: services
                    )
                } label: {
                    selectionRow(
                        title: "Then",
                        value: countDescription(
                            arrayBinding("then").wrappedValue.count,
                            singular: "action"
                        )
                    )
                }

                NavigationLink {
                    NestedAutomationBlockListView(
                        title: "Otherwise",
                        group: .action,
                        values: arrayBinding("else"),
                        entities: entities,
                        services: services
                    )
                } label: {
                    selectionRow(
                        title: "Otherwise",
                        value: countDescription(
                            arrayBinding("else").wrappedValue.count,
                            singular: "action"
                        )
                    )
                }
            }
        case (.action, "choose"):
            Section {
                NavigationLink {
                    ChooseActionEditorView(
                        block: $block,
                        entities: entities,
                        services: services
                    )
                } label: {
                    selectionRow(
                        title: "Options",
                        value: countDescription(
                            arrayBinding("choose").wrappedValue.count,
                            singular: "option"
                        )
                    )
                }
            } header: {
                Text("Choose")
            } footer: {
                Text("Home Assistant runs the first option whose conditions match, or Otherwise if none match.")
            }
        case (.action, "repeat"):
            Section("Repeat") {
                NavigationLink {
                    RepeatActionEditorView(
                        block: $block,
                        entities: entities,
                        services: services
                    )
                } label: {
                    selectionRow(title: "Loop", value: repeatSummary)
                }
            }
        case (.action, "parallel"):
            Section {
                NavigationLink {
                    ParallelActionEditorView(
                        block: $block,
                        entities: entities,
                        services: services
                    )
                } label: {
                    selectionRow(
                        title: "Branches",
                        value: countDescription(
                            arrayBinding("parallel").wrappedValue.count,
                            singular: "branch"
                        )
                    )
                }
            } header: {
                Text("Parallel")
            } footer: {
                Text("Every branch starts at the same time.")
            }
        case (.action, "variables"):
            Section("Variables") {
                NavigationLink {
                    AutomationVariablesEditorView(block: $block)
                } label: {
                    selectionRow(
                        title: "Values",
                        value: countDescription(
                            block.configuration["variables"]?.objectValue?.count ?? 0,
                            singular: "variable"
                        )
                    )
                }
            }
        case (.action, "condition"):
            Section("Condition") {
                NavigationLink {
                    AutomationBlockEditorView(
                        group: .condition,
                        block: $block,
                        entities: entities,
                        services: services
                    )
                } label: {
                    selectionRow(
                        title: "Only Continue If",
                        value: block.displayTitle(in: .condition)
                    )
                }
            }
        default:
            Section {
                NavigationLink {
                    AutomationVisualFieldsEditorView(
                        title: "\(group.singularTitle) Options",
                        configuration: $block.configuration,
                        entities: entities
                    )
                } label: {
                    selectionRow(
                        title: "Options",
                        value: countDescription(
                            block.configuration.count,
                            singular: "field"
                        )
                    )
                }
            } header: {
                Text("Configuration")
            } footer: {
                Text("CasaGlow preserves integration-specific fields and lets you edit them as controls instead of code.")
            }
        }
    }

    private var kindBinding: Binding<String> {
        Binding(
            get: { block.kind(in: group) },
            set: { newKind in
                let alias = block.string("alias")
                let enabled = block.bool("enabled")
                block = AutomationBlockTemplate.defaultBlock(
                    kind: newKind,
                    group: group
                )
                if let alias { block.setString(alias, for: "alias") }
                if let enabled { block.setBool(enabled, for: "enabled") }
            }
        )
    }

    private func stringBinding(
        _ key: String,
        fallback: String = ""
    ) -> Binding<String> {
        Binding(
            get: { block.string(key) ?? fallback },
            set: { block.setString($0, for: key) }
        )
    }

    private func valueStringBinding(_ key: String) -> Binding<String> {
        Binding(
            get: {
                guard let value = block.configuration[key] else { return "" }
                if case .string(let string) = value { return string }
                return value.prettyJSONString()
            },
            set: { block.setString($0, for: key) }
        )
    }

    private func arrayBinding(_ key: String) -> Binding<[HAJSONValue]> {
        Binding(
            get: { block.configuration[key]?.arrayValue ?? [] },
            set: { block.configuration[key] = .array($0) }
        )
    }

    private func countDescription(_ count: Int, singular: String) -> String {
        count == 1 ? "1 \(singular)" : "\(count) \(singular)s"
    }

    private var repeatSummary: String {
        guard let repeatObject = block.configuration["repeat"]?.objectValue else {
            return "Choose"
        }
        if repeatObject["while"] != nil { return "While conditions match" }
        if repeatObject["until"] != nil { return "Until conditions match" }
        if repeatObject["for_each"] != nil { return "For each item" }
        if let count = repeatObject["count"] {
            switch count {
            case .number(let value):
                return "\(Int(value)) times"
            case .string(let value):
                return "\(value) times"
            default:
                break
            }
        }
        return "Choose"
    }

    private var timeoutSection: some View {
        Section("Timeout") {
            TextField(
                "Timeout (optional, 00:00:00)",
                text: valueStringBinding("timeout")
            )
            .keyboardType(.numbersAndPunctuation)

            Toggle(
                "Continue When Time Runs Out",
                isOn: Binding(
                    get: {
                        guard case .bool(let value) = block.configuration["continue_on_timeout"]
                        else { return true }
                        return value
                    },
                    set: { block.configuration["continue_on_timeout"] = .bool($0) }
                )
            )
        }
    }

    @ViewBuilder
    private func entityNavigation(
        title: String,
        key: String,
        domains: Set<String>? = nil
    ) -> some View {
        NavigationLink {
            EntitySelectionView(
                entities: domains.map { allowed in
                    entities.filter { allowed.contains($0.domain) }
                } ?? entities,
                selectedID: block.string(key)
            ) { selected in
                block.setString(selected.id, for: key)
            }
        } label: {
            selectionRow(
                title: title,
                value: entityName(for: block.string(key))
            )
        }
    }

    private func entityName(for id: String?) -> String {
        guard let id else { return "Choose" }
        return entities.first(where: { $0.id == id })?.name ?? id
    }

    private var serviceDisplayName: String {
        let id = block.string("action") ?? block.string("service")
        guard let id else { return "Choose" }
        return services.first(where: { $0.id == id })?.name ?? id
    }

    private var selectedService: HAServiceChoice? {
        let id = block.string("action") ?? block.string("service")
        return services.first(where: { $0.id == id })
    }

    @ViewBuilder
    private func serviceFieldEditor(_ field: HAServiceFieldChoice) -> some View {
        switch field.kind {
        case .boolean:
            Toggle(
                field.name,
                isOn: Binding(
                    get: {
                        guard case .bool(let value) = block.nestedValue("data", field.id) else {
                            return false
                        }
                        return value
                    },
                    set: {
                        block.setNestedValue(
                            .bool($0),
                            firstKey: "data",
                            secondKey: field.id
                        )
                    }
                )
            )
        case .number:
            TextField(
                field.required ? field.name : "\(field.name) (optional)",
                text: serviceFieldTextBinding(field)
            )
            .keyboardType(.decimalPad)
        case .entity:
            NavigationLink {
                EntitySelectionView(
                    entities: entities,
                    selectedID: serviceFieldString(field)
                ) { selected in
                    block.setNestedValue(
                        .string(selected.id),
                        firstKey: "data",
                        secondKey: field.id
                    )
                }
            } label: {
                selectionRow(
                    title: field.name,
                    value: entityName(for: serviceFieldString(field))
                )
            }
        case .select(let options):
            Picker(field.name, selection: serviceFieldTextBinding(field)) {
                if !field.required {
                    Text("Not set").tag("")
                }
                ForEach(options, id: \.self) { option in
                    Text(option.replacingOccurrences(of: "_", with: " ").capitalized)
                        .tag(option)
                }
            }
        case .text:
            TextField(
                field.required ? field.name : "\(field.name) (optional)",
                text: serviceFieldTextBinding(field),
                axis: .vertical
            )
            .lineLimit(1...4)
        }
    }

    private func serviceFieldString(_ field: HAServiceFieldChoice) -> String? {
        guard let value = block.nestedValue("data", field.id) else { return nil }
        switch value {
        case .string(let string):
            return string
        case .number(let number):
            return number.rounded() == number
                ? String(Int(number))
                : String(number)
        case .bool(let bool):
            return bool ? "true" : "false"
        default:
            return value.prettyJSONString()
        }
    }

    private func serviceFieldTextBinding(
        _ field: HAServiceFieldChoice
    ) -> Binding<String> {
        Binding(
            get: { serviceFieldString(field) ?? "" },
            set: { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    block.setNestedValue(
                        nil,
                        firstKey: "data",
                        secondKey: field.id
                    )
                    return
                }

                let value: HAJSONValue
                if field.kind == .number, let number = Double(trimmed) {
                    value = .number(number)
                } else {
                    value = .string(trimmed)
                }
                block.setNestedValue(
                    value,
                    firstKey: "data",
                    secondKey: field.id
                )
            }
        )
    }

    private func selectionRow(title: String, value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func templateSection(title: String, key: String) -> some View {
        Section(title) {
            TextEditor(text: stringBinding(key))
                .font(.body.monospaced())
                .frame(minHeight: 120)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
    }

    private var editorBackground: some View {
        LinearGradient(
            colors: CasaGlowDashboardView.Palette.backgroundGradientColors,
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .ignoresSafeArea()
    }
}

private struct NestedBlockEditTarget: Identifiable {
    let index: Int
    var id: Int { index }
}

private struct NestedAutomationBlockListView: View {
    let title: String
    let group: AutomationBlockGroup
    @Binding var values: [HAJSONValue]
    let entities: [HAEntityChoice]
    let services: [HAServiceChoice]

    @State private var editingTarget: NestedBlockEditTarget?

    var body: some View {
        List {
            if values.isEmpty {
                ContentUnavailableView(
                    "Nothing Added",
                    systemImage: group.symbol,
                    description: Text(emptyDescription)
                )
                .listRowBackground(Color.clear)
            } else {
                Section {
                    ForEach(values.indices, id: \.self) { index in
                        Button {
                            editingTarget = NestedBlockEditTarget(index: index)
                        } label: {
                            nestedRow(for: block(at: index))
                        }
                        .buttonStyle(.plain)
                    }
                    .onDelete { values.remove(atOffsets: $0) }
                    .onMove { values.move(fromOffsets: $0, toOffset: $1) }
                }
            }

            Section {
                Menu {
                    ForEach(AutomationBlockTemplate.options(for: group)) { option in
                        Button {
                            values.append(.object(option.block.configuration))
                            editingTarget = NestedBlockEditTarget(
                                index: values.count - 1
                            )
                        } label: {
                            Label(option.title, systemImage: option.symbol)
                        }
                    }
                } label: {
                    Label(group.singularTitle, systemImage: "plus")
                }
                .tint(.orange)
            }
        }
        .scrollContentBackground(.hidden)
        .background(automationEditorBackground)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if values.count > 1 {
                EditButton()
            }
        }
        .sheet(item: $editingTarget) { target in
            AutomationBlockEditorView(
                group: group,
                block: blockBinding(at: target.index),
                entities: entities,
                services: services
            )
            .presentationDetents([.large])
            .presentationDragIndicator(.hidden)
            .presentationCornerRadius(32)
        }
    }

    private var emptyDescription: String {
        switch group {
        case .trigger: "Add a trigger that can continue this path."
        case .condition: "Add a condition using plain-language controls."
        case .action: "Add an action to run in this path."
        }
    }

    private func block(at index: Int) -> AutomationBlock {
        guard values.indices.contains(index) else {
            return AutomationBlockTemplate.defaultBlock(kind: "custom", group: group)
        }
        switch values[index] {
        case .object(let object):
            return AutomationBlock(configuration: object)
        case .string(let template) where group == .condition:
            return AutomationBlock(configuration: [
                "condition": .string("template"),
                "value_template": .string(template)
            ])
        default:
            return AutomationBlock(configuration: ["value": values[index]])
        }
    }

    private func blockBinding(at index: Int) -> Binding<AutomationBlock> {
        Binding(
            get: { block(at: index) },
            set: { updated in
                guard values.indices.contains(index) else { return }
                values[index] = .object(updated.configuration)
            }
        )
    }

    private func nestedRow(for block: AutomationBlock) -> some View {
        HStack(spacing: 12) {
            Image(systemName: AutomationBlockTemplate.symbol(
                for: block.kind(in: group),
                group: group
            ))
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(CasaGlowDashboardView.Palette.glyphAmber)
            .frame(width: 36, height: 36)
            .background(Color.black.opacity(0.16), in: Circle())

            VStack(alignment: .leading, spacing: 2) {
                Text(friendlyBlockTitle(block, group: group, services: services))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(friendlyBlockSubtitle(block, group: group, entities: entities))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}

private struct ChooseActionEditorView: View {
    @Binding var block: AutomationBlock
    let entities: [HAEntityChoice]
    let services: [HAServiceChoice]

    var body: some View {
        List {
            Section("Options") {
                ForEach(choices.indices, id: \.self) { index in
                    NavigationLink {
                        ChooseBranchEditorView(
                            title: "Option \(index + 1)",
                            branch: choiceBinding(at: index),
                            entities: entities,
                            services: services
                        )
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(choiceTitle(at: index))
                                .font(.headline)
                            Text(choiceSummary(at: index))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { offsets in
                    var updated = choices
                    updated.remove(atOffsets: offsets)
                    choices = updated
                }
                .onMove { source, destination in
                    var updated = choices
                    updated.move(fromOffsets: source, toOffset: destination)
                    choices = updated
                }

                Button {
                    var updated = choices
                    updated.append(.object([
                        "conditions": .array([]),
                        "sequence": .array([])
                    ]))
                    choices = updated
                } label: {
                    Label("Add Option", systemImage: "plus")
                }
            }

            Section {
                NavigationLink {
                    NestedAutomationBlockListView(
                        title: "Otherwise",
                        group: .action,
                        values: defaultActionsBinding,
                        entities: entities,
                        services: services
                    )
                } label: {
                    HStack {
                        Text("Otherwise")
                        Spacer()
                        Text(itemCount(defaultActions.count, singular: "action"))
                            .foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("Runs only when none of the options above match.")
            }
        }
        .scrollContentBackground(.hidden)
        .background(automationEditorBackground)
        .navigationTitle("Choose")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if choices.count > 1 {
                EditButton()
            }
        }
    }

    private var choices: [HAJSONValue] {
        get { block.configuration["choose"]?.arrayValue ?? [] }
        nonmutating set { block.configuration["choose"] = .array(newValue) }
    }

    private var defaultActions: [HAJSONValue] {
        block.configuration["default"]?.arrayValue ?? []
    }

    private var defaultActionsBinding: Binding<[HAJSONValue]> {
        Binding(
            get: { defaultActions },
            set: { block.configuration["default"] = .array($0) }
        )
    }

    private func choiceBinding(at index: Int) -> Binding<[String: HAJSONValue]> {
        Binding(
            get: {
                guard choices.indices.contains(index) else { return [:] }
                return choices[index].objectValue ?? [:]
            },
            set: { updatedBranch in
                var updated = choices
                guard updated.indices.contains(index) else { return }
                updated[index] = .object(updatedBranch)
                choices = updated
            }
        )
    }

    private func choiceTitle(at index: Int) -> String {
        let branch = choices[index].objectValue ?? [:]
        guard case .string(let alias) = branch["alias"], !alias.isEmpty else {
            return "Option \(index + 1)"
        }
        return alias
    }

    private func choiceSummary(at index: Int) -> String {
        let branch = choices[index].objectValue ?? [:]
        let conditions = branch["conditions"]?.arrayValue?.count ?? 0
        let actions = branch["sequence"]?.arrayValue?.count ?? 0
        return "\(itemCount(conditions, singular: "condition")) · \(itemCount(actions, singular: "action"))"
    }
}

private struct ChooseBranchEditorView: View {
    let title: String
    @Binding var branch: [String: HAJSONValue]
    let entities: [HAEntityChoice]
    let services: [HAServiceChoice]

    var body: some View {
        Form {
            Section("Name") {
                TextField("Optional name", text: aliasBinding)
            }

            Section {
                NavigationLink {
                    NestedAutomationBlockListView(
                        title: "Conditions",
                        group: .condition,
                        values: arrayBinding("conditions"),
                        entities: entities,
                        services: services
                    )
                } label: {
                    countRow("Conditions", count: array("conditions").count, singular: "condition")
                }

                NavigationLink {
                    NestedAutomationBlockListView(
                        title: "Actions",
                        group: .action,
                        values: arrayBinding("sequence"),
                        entities: entities,
                        services: services
                    )
                } label: {
                    countRow("Actions", count: array("sequence").count, singular: "action")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(automationEditorBackground)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var aliasBinding: Binding<String> {
        Binding(
            get: {
                guard case .string(let value) = branch["alias"] else { return "" }
                return value
            },
            set: {
                if $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    branch.removeValue(forKey: "alias")
                } else {
                    branch["alias"] = .string($0)
                }
            }
        )
    }

    private func array(_ key: String) -> [HAJSONValue] {
        branch[key]?.arrayValue ?? []
    }

    private func arrayBinding(_ key: String) -> Binding<[HAJSONValue]> {
        Binding(
            get: { array(key) },
            set: { branch[key] = .array($0) }
        )
    }
}

private struct RepeatActionEditorView: View {
    private enum LoopMode: String, CaseIterable, Identifiable {
        case count
        case whileConditions
        case untilConditions
        case forEach

        var id: Self { self }
        var title: String {
            switch self {
            case .count: "A Number of Times"
            case .whileConditions: "While"
            case .untilConditions: "Until"
            case .forEach: "For Each Item"
            }
        }
    }

    @Binding var block: AutomationBlock
    let entities: [HAEntityChoice]
    let services: [HAServiceChoice]

    var body: some View {
        Form {
            Section("Repeat") {
                Picker("Loop Type", selection: modeBinding) {
                    ForEach(LoopMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }

                switch mode {
                case .count:
                    TextField("Number of times", text: repeatTextBinding("count"))
                        .keyboardType(.numberPad)
                case .whileConditions:
                    NavigationLink {
                        NestedAutomationBlockListView(
                            title: "While",
                            group: .condition,
                            values: repeatArrayBinding("while"),
                            entities: entities,
                            services: services
                        )
                    } label: {
                        countRow(
                            "Conditions",
                            count: repeatArray("while").count,
                            singular: "condition"
                        )
                    }
                case .untilConditions:
                    NavigationLink {
                        NestedAutomationBlockListView(
                            title: "Until",
                            group: .condition,
                            values: repeatArrayBinding("until"),
                            entities: entities,
                            services: services
                        )
                    } label: {
                        countRow(
                            "Conditions",
                            count: repeatArray("until").count,
                            singular: "condition"
                        )
                    }
                case .forEach:
                    NavigationLink {
                        SimpleValueListEditorView(
                            title: "Items",
                            values: repeatArrayBinding("for_each")
                        )
                    } label: {
                        countRow(
                            "Items",
                            count: repeatArray("for_each").count,
                            singular: "item"
                        )
                    }
                }
            }

            Section {
                NavigationLink {
                    NestedAutomationBlockListView(
                        title: "Actions to Repeat",
                        group: .action,
                        values: repeatArrayBinding("sequence"),
                        entities: entities,
                        services: services
                    )
                } label: {
                    countRow(
                        "Actions",
                        count: repeatArray("sequence").count,
                        singular: "action"
                    )
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(automationEditorBackground)
        .navigationTitle("Repeat")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var repeatObject: [String: HAJSONValue] {
        get { block.configuration["repeat"]?.objectValue ?? [:] }
        nonmutating set { block.configuration["repeat"] = .object(newValue) }
    }

    private var mode: LoopMode {
        if repeatObject["while"] != nil { return .whileConditions }
        if repeatObject["until"] != nil { return .untilConditions }
        if repeatObject["for_each"] != nil { return .forEach }
        return .count
    }

    private var modeBinding: Binding<LoopMode> {
        Binding(
            get: { mode },
            set: { newMode in
                let sequence = repeatObject["sequence"] ?? .array([])
                var replacement: [String: HAJSONValue] = ["sequence": sequence]
                switch newMode {
                case .count:
                    replacement["count"] = .number(1)
                case .whileConditions:
                    replacement["while"] = .array([])
                case .untilConditions:
                    replacement["until"] = .array([])
                case .forEach:
                    replacement["for_each"] = .array([])
                }
                repeatObject = replacement
            }
        )
    }

    private func repeatArray(_ key: String) -> [HAJSONValue] {
        repeatObject[key]?.arrayValue ?? []
    }

    private func repeatArrayBinding(_ key: String) -> Binding<[HAJSONValue]> {
        Binding(
            get: { repeatArray(key) },
            set: {
                var updated = repeatObject
                updated[key] = .array($0)
                repeatObject = updated
            }
        )
    }

    private func repeatTextBinding(_ key: String) -> Binding<String> {
        Binding(
            get: {
                switch repeatObject[key] {
                case .number(let value): String(Int(value))
                case .string(let value): value
                default: ""
                }
            },
            set: {
                var updated = repeatObject
                if let value = Double($0) {
                    updated[key] = .number(value)
                } else {
                    updated[key] = .string($0)
                }
                repeatObject = updated
            }
        )
    }
}

private struct ParallelActionEditorView: View {
    @Binding var block: AutomationBlock
    let entities: [HAEntityChoice]
    let services: [HAServiceChoice]

    var body: some View {
        List {
            Section("Branches") {
                ForEach(branches.indices, id: \.self) { index in
                    NavigationLink {
                        NestedAutomationBlockListView(
                            title: "Branch \(index + 1)",
                            group: .action,
                            values: branchSequenceBinding(at: index),
                            entities: entities,
                            services: services
                        )
                    } label: {
                        countRow(
                            "Branch \(index + 1)",
                            count: branchSequence(at: index).count,
                            singular: "action"
                        )
                    }
                }
                .onDelete { offsets in
                    var updated = branches
                    updated.remove(atOffsets: offsets)
                    branches = updated
                }
                .onMove { source, destination in
                    var updated = branches
                    updated.move(fromOffsets: source, toOffset: destination)
                    branches = updated
                }

                Button {
                    var updated = branches
                    updated.append(.object(["sequence": .array([])]))
                    branches = updated
                } label: {
                    Label("Add Branch", systemImage: "plus")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(automationEditorBackground)
        .navigationTitle("Parallel Actions")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if branches.count > 1 {
                EditButton()
            }
        }
    }

    private var branches: [HAJSONValue] {
        get { block.configuration["parallel"]?.arrayValue ?? [] }
        nonmutating set { block.configuration["parallel"] = .array(newValue) }
    }

    private func branchSequence(at index: Int) -> [HAJSONValue] {
        guard branches.indices.contains(index) else { return [] }
        let value = branches[index]
        if let object = value.objectValue,
           let sequence = object["sequence"]?.arrayValue {
            return sequence
        }
        return value.arrayValue ?? []
    }

    private func branchSequenceBinding(at index: Int) -> Binding<[HAJSONValue]> {
        Binding(
            get: { branchSequence(at: index) },
            set: { sequence in
                var updated = branches
                guard updated.indices.contains(index) else { return }
                var object = updated[index].objectValue ?? [:]
                object["sequence"] = .array(sequence)
                updated[index] = .object(object)
                branches = updated
            }
        )
    }
}

private struct AutomationVariablesEditorView: View {
    @Binding var block: AutomationBlock
    @State private var newName = ""
    @State private var newValue = ""

    var body: some View {
        Form {
            if variables.isEmpty {
                Section {
                    Text("Add named values that later actions can use.")
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(variableKeys, id: \.self) { key in
                    Section {
                        TextField("Value", text: valueBinding(for: key), axis: .vertical)
                            .lineLimit(1...4)
                        Button("Remove \(friendlyKey(key))", role: .destructive) {
                            var updated = variables
                            updated.removeValue(forKey: key)
                            variables = updated
                        }
                    } header: {
                        Text(friendlyKey(key))
                    }
                }
            }

            Section("Add Variable") {
                TextField("Name", text: $newName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Value", text: $newValue, axis: .vertical)
                    .lineLimit(1...4)
                Button("Add") {
                    let key = normalizedVariableName(newName)
                    guard !key.isEmpty else { return }
                    var updated = variables
                    updated[key] = inferredValue(newValue)
                    variables = updated
                    newName = ""
                    newValue = ""
                }
                .disabled(normalizedVariableName(newName).isEmpty)
            }
        }
        .scrollContentBackground(.hidden)
        .background(automationEditorBackground)
        .navigationTitle("Variables")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var variables: [String: HAJSONValue] {
        get { block.configuration["variables"]?.objectValue ?? [:] }
        nonmutating set { block.configuration["variables"] = .object(newValue) }
    }

    private var variableKeys: [String] {
        variables.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending })
    }

    private func valueBinding(for key: String) -> Binding<String> {
        Binding(
            get: { displayValue(variables[key]) },
            set: {
                var updated = variables
                updated[key] = inferredValue($0)
                variables = updated
            }
        )
    }
}

private struct SimpleValueListEditorView: View {
    let title: String
    @Binding var values: [HAJSONValue]
    @State private var newValue = ""

    var body: some View {
        List {
            Section {
                ForEach(values.indices, id: \.self) { index in
                    TextField("Item", text: valueBinding(at: index))
                }
                .onDelete { values.remove(atOffsets: $0) }
                .onMove { values.move(fromOffsets: $0, toOffset: $1) }
            }

            Section {
                TextField("New item", text: $newValue)
                Button("Add Item") {
                    values.append(inferredValue(newValue))
                    newValue = ""
                }
                .disabled(newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .scrollContentBackground(.hidden)
        .background(automationEditorBackground)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if values.count > 1 {
                EditButton()
            }
        }
    }

    private func valueBinding(at index: Int) -> Binding<String> {
        Binding(
            get: {
                guard values.indices.contains(index) else { return "" }
                return displayValue(values[index])
            },
            set: {
                guard values.indices.contains(index) else { return }
                values[index] = inferredValue($0)
            }
        )
    }
}

private enum VisualFieldType: String, CaseIterable, Identifiable {
    case text
    case number
    case toggle
    case list
    case group

    var id: Self { self }
    var title: String {
        switch self {
        case .text: "Text"
        case .number: "Number"
        case .toggle: "On or Off"
        case .list: "List"
        case .group: "Group"
        }
    }

    var initialValue: HAJSONValue {
        switch self {
        case .text: .string("")
        case .number: .number(0)
        case .toggle: .bool(false)
        case .list: .array([])
        case .group: .object([:])
        }
    }
}

private struct AutomationVisualFieldsEditorView: View {
    let title: String
    @Binding var configuration: [String: HAJSONValue]
    let entities: [HAEntityChoice]

    @State private var newFieldName = ""
    @State private var newFieldType: VisualFieldType = .text

    var body: some View {
        Form {
            if configuration.isEmpty {
                Section {
                    Text("No extra options are set.")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    ForEach(sortedKeys, id: \.self) { key in
                        NavigationLink {
                            AutomationVisualValueEditorView(
                                title: friendlyKey(key),
                                fieldKey: key,
                                value: valueBinding(for: key),
                                entities: entities
                            )
                        } label: {
                            HStack {
                                Text(friendlyKey(key))
                                Spacer()
                                Text(valueSummary(configuration[key]))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            configuration.removeValue(forKey: sortedKeys[index])
                        }
                    }
                }
            }

            Section("Add Option") {
                TextField("Option name", text: $newFieldName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Picker("Value type", selection: $newFieldType) {
                    ForEach(VisualFieldType.allCases) { type in
                        Text(type.title).tag(type)
                    }
                }
                Button("Add Option") {
                    let key = normalizedFieldName(newFieldName)
                    guard !key.isEmpty else { return }
                    configuration[key] = newFieldType.initialValue
                    newFieldName = ""
                    newFieldType = .text
                }
                .disabled(normalizedFieldName(newFieldName).isEmpty)
            }
        }
        .scrollContentBackground(.hidden)
        .background(automationEditorBackground)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var sortedKeys: [String] {
        configuration.keys.sorted {
            friendlyKey($0).localizedStandardCompare(friendlyKey($1)) == .orderedAscending
        }
    }

    private func valueBinding(for key: String) -> Binding<HAJSONValue> {
        Binding(
            get: { configuration[key] ?? .null },
            set: { configuration[key] = $0 }
        )
    }
}

private struct AutomationVisualValueEditorView: View {
    let title: String
    let fieldKey: String
    @Binding var value: HAJSONValue
    let entities: [HAEntityChoice]

    @State private var newListType: VisualFieldType = .text

    var body: some View {
        Form {
            Section {
                Picker("Value type", selection: typeBinding) {
                    ForEach(VisualFieldType.allCases) { type in
                        Text(type.title).tag(type)
                    }
                }
            }

            switch value {
            case .string:
                Section {
                    if isEntityField {
                        NavigationLink {
                            EntitySelectionView(
                                entities: entities,
                                selectedID: stringValue
                            ) { selected in
                                value = .string(selected.id)
                            }
                        } label: {
                            HStack {
                                Text("Entity")
                                Spacer()
                                Text(entityDisplayName)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        TextField(title, text: stringBinding, axis: .vertical)
                            .lineLimit(1...6)
                    }
                }
            case .number:
                Section {
                    TextField(title, text: numberBinding)
                        .keyboardType(.decimalPad)
                }
            case .bool:
                Section {
                    Toggle(title, isOn: boolBinding)
                }
            case .array(let values):
                Section {
                    if values.isEmpty {
                        Text("No items")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(values.indices, id: \.self) { index in
                            NavigationLink {
                                AutomationVisualValueEditorView(
                                    title: "Item \(index + 1)",
                                    fieldKey: fieldKey,
                                    value: arrayValueBinding(at: index),
                                    entities: entities
                                )
                            } label: {
                                HStack {
                                    Text("Item \(index + 1)")
                                    Spacer()
                                    Text(valueSummary(values[index]))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .onDelete { offsets in
                            var updated = value.arrayValue ?? []
                            updated.remove(atOffsets: offsets)
                            value = .array(updated)
                        }
                        .onMove { source, destination in
                            var updated = value.arrayValue ?? []
                            updated.move(fromOffsets: source, toOffset: destination)
                            value = .array(updated)
                        }
                    }
                }

                Section("Add Item") {
                    Picker("Value type", selection: $newListType) {
                        ForEach(VisualFieldType.allCases) { type in
                            Text(type.title).tag(type)
                        }
                    }
                    Button("Add Item") {
                        var updated = value.arrayValue ?? []
                        updated.append(newListType.initialValue)
                        value = .array(updated)
                    }
                }
            case .object(let object):
                Section {
                    NavigationLink {
                        AutomationVisualFieldsEditorView(
                            title: title,
                            configuration: objectBinding,
                            entities: entities
                        )
                    } label: {
                        HStack {
                            Text("Fields")
                            Spacer()
                            Text(itemCount(object.count, singular: "field"))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            case .null:
                Section {
                    Text("Choose a value type above.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(automationEditorBackground)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if value.arrayValue?.count ?? 0 > 1 {
                EditButton()
            }
        }
    }

    private var type: VisualFieldType {
        switch value {
        case .string, .null: .text
        case .number: .number
        case .bool: .toggle
        case .array: .list
        case .object: .group
        }
    }

    private var typeBinding: Binding<VisualFieldType> {
        Binding(
            get: { type },
            set: { newType in
                guard newType != type else { return }
                value = newType.initialValue
            }
        )
    }

    private var isEntityField: Bool {
        fieldKey == "entity_id" || fieldKey.hasSuffix("_entity_id")
    }

    private var stringValue: String? {
        guard case .string(let value) = value else { return nil }
        return value.isEmpty ? nil : value
    }

    private var entityDisplayName: String {
        guard let stringValue else { return "Choose" }
        return entities.first(where: { $0.id == stringValue })?.name ?? stringValue
    }

    private var stringBinding: Binding<String> {
        Binding(
            get: {
                guard case .string(let value) = value else { return "" }
                return value
            },
            set: { value = .string($0) }
        )
    }

    private var numberBinding: Binding<String> {
        Binding(
            get: {
                guard case .number(let value) = value else { return "" }
                return value.rounded() == value ? String(Int(value)) : String(value)
            },
            set: {
                if let number = Double($0) {
                    value = .number(number)
                }
            }
        )
    }

    private var boolBinding: Binding<Bool> {
        Binding(
            get: {
                guard case .bool(let value) = value else { return false }
                return value
            },
            set: { value = .bool($0) }
        )
    }

    private var objectBinding: Binding<[String: HAJSONValue]> {
        Binding(
            get: { value.objectValue ?? [:] },
            set: { value = .object($0) }
        )
    }

    private func arrayValueBinding(at index: Int) -> Binding<HAJSONValue> {
        Binding(
            get: {
                let values = value.arrayValue ?? []
                guard values.indices.contains(index) else { return .null }
                return values[index]
            },
            set: { updatedValue in
                var values = value.arrayValue ?? []
                guard values.indices.contains(index) else { return }
                values[index] = updatedValue
                value = .array(values)
            }
        )
    }
}

private var automationEditorBackground: some View {
    LinearGradient(
        colors: CasaGlowDashboardView.Palette.backgroundGradientColors,
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
    .ignoresSafeArea()
}

private func friendlyBlockTitle(
    _ block: AutomationBlock,
    group: AutomationBlockGroup,
    services: [HAServiceChoice]
) -> String {
    if group == .action,
       block.kind(in: group) == "service",
       let serviceID = block.string("action") ?? block.string("service"),
       let service = services.first(where: { $0.id == serviceID }) {
        return service.name
    }
    return block.displayTitle(in: group)
}

private func friendlyBlockSubtitle(
    _ block: AutomationBlock,
    group: AutomationBlockGroup,
    entities: [HAEntityChoice]
) -> String {
    let directEntityValue = block.configuration["entity_id"]
    let targetEntityValue = block.configuration["target"]?.objectValue?["entity_id"]
    let ids = entityIDs(from: directEntityValue ?? targetEntityValue)
    if !ids.isEmpty {
        return ids.map { id in
            entities.first(where: { $0.id == id })?.name ?? id
        }
        .joined(separator: ", ")
    }
    return block.displaySubtitle(in: group)
}

private func entityIDs(from value: HAJSONValue?) -> [String] {
    switch value {
    case .string(let id):
        return id.isEmpty ? [] : [id]
    case .array(let values):
        return values.compactMap {
            guard case .string(let id) = $0, !id.isEmpty else { return nil }
            return id
        }
    default:
        return []
    }
}

private func countRow(_ title: String, count: Int, singular: String) -> some View {
    HStack {
        Text(title)
        Spacer()
        Text(itemCount(count, singular: singular))
            .foregroundStyle(.secondary)
    }
}

private func itemCount(_ count: Int, singular: String) -> String {
    count == 1 ? "1 \(singular)" : "\(count) \(singular)s"
}

private func friendlyKey(_ key: String) -> String {
    key.replacingOccurrences(of: "_", with: " ").capitalized
}

private func normalizedVariableName(_ value: String) -> String {
    value
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
        .replacingOccurrences(of: " ", with: "_")
        .filter { $0.isLetter || $0.isNumber || $0 == "_" }
}

private func normalizedFieldName(_ value: String) -> String {
    value
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
        .replacingOccurrences(of: " ", with: "_")
        .filter { $0.isLetter || $0.isNumber || $0 == "_" }
}

private func valueSummary(_ value: HAJSONValue?) -> String {
    switch value {
    case .string(let value): value.isEmpty ? "Empty" : value
    case .number(let value):
        value.rounded() == value ? String(Int(value)) : String(value)
    case .bool(let value): value ? "On" : "Off"
    case .array(let values): itemCount(values.count, singular: "item")
    case .object(let object): itemCount(object.count, singular: "field")
    case .null, nil: "Empty"
    }
}

private func displayValue(_ value: HAJSONValue?) -> String {
    switch value {
    case .string(let value): value
    case .number(let value):
        value.rounded() == value ? String(Int(value)) : String(value)
    case .bool(let value): value ? "true" : "false"
    case .null: ""
    case .array, .object: value?.prettyJSONString() ?? ""
    case nil: ""
    }
}

private func inferredValue(_ value: String) -> HAJSONValue {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.lowercased() == "true" { return .bool(true) }
    if trimmed.lowercased() == "false" { return .bool(false) }
    if let number = Double(trimmed) { return .number(number) }
    return .string(trimmed)
}

private struct EntitySelectionView: View {
    let entities: [HAEntityChoice]
    let selectedID: String?
    let onSelect: (HAEntityChoice) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""

    private var visibleEntities: [HAEntityChoice] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return entities }
        return entities.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.id.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        List(visibleEntities) { entity in
            Button {
                onSelect(entity)
                dismiss()
            } label: {
                HStack(spacing: 12) {
                    Group {
                        if let iconSlug = entity.iconSlug {
                            MDIIcon(
                                iconSlug: iconSlug,
                                size: 21,
                                fallbackSymbol: fallbackSymbol(for: entity.domain)
                            )
                        } else {
                            Image(systemName: fallbackSymbol(for: entity.domain))
                                .font(.system(size: 18, weight: .semibold))
                        }
                    }
                    .foregroundStyle(.primary)
                    .frame(width: 28, height: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entity.name)
                            .foregroundStyle(.primary)
                        Text("\(entity.id) · \(entity.state)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if entity.id == selectedID {
                        Image(systemName: "checkmark")
                            .font(.body.weight(.bold))
                            .foregroundStyle(.orange)
                    }
                }
            }
            .buttonStyle(.plain)
        }
        .navigationTitle("Choose Entity")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Name or entity ID")
    }

    private func fallbackSymbol(for domain: String) -> String {
        switch domain {
        case "light": "lightbulb.fill"
        case "switch": "switch.2"
        case "person", "device_tracker": "person.fill"
        case "zone": "location.fill"
        case "sensor", "binary_sensor": "sensor.fill"
        case "media_player": "play.rectangle.fill"
        case "climate": "thermometer.medium"
        case "lock": "lock.fill"
        default: "square.grid.2x2.fill"
        }
    }
}

private struct ServiceSelectionView: View {
    let services: [HAServiceChoice]
    let selectedID: String?
    let onSelect: (HAServiceChoice) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""

    private var visibleServices: [HAServiceChoice] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return services }
        return services.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.id.localizedCaseInsensitiveContains(query)
                || $0.description.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        List(visibleServices) { service in
            Button {
                onSelect(service)
                dismiss()
            } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(service.name)
                            .foregroundStyle(.primary)
                        Text(service.id)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        if !service.description.isEmpty {
                            Text(service.description)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer()
                    if service.id == selectedID {
                        Image(systemName: "checkmark")
                            .font(.body.weight(.bold))
                            .foregroundStyle(.orange)
                    }
                }
            }
            .buttonStyle(.plain)
        }
        .navigationTitle("Choose Action")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Action or domain")
    }
}

private struct AutomationBlockJSONEditor: View {
    let group: AutomationBlockGroup
    @Binding var block: AutomationBlock

    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var errorMessage: String?

    init(group: AutomationBlockGroup, block: Binding<AutomationBlock>) {
        self.group = group
        _block = block
        _text = State(initialValue: HAJSONValue.object(block.wrappedValue.configuration).prettyJSONString())
    }

    var body: some View {
        JSONTextEditor(
            title: "Advanced \(group.singularTitle)",
            text: $text,
            errorMessage: errorMessage
        ) {
            do {
                let value = try HAJSONValue.parseObject(text)
                guard case .object(let object) = value else { return }
                block.configuration = object
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

private struct AutomationDocumentJSONEditor: View {
    @Binding var draft: AutomationDraft

    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var errorMessage: String?

    init(draft: Binding<AutomationDraft>) {
        _draft = draft
        _text = State(initialValue: draft.wrappedValue.jsonValue.prettyJSONString())
    }

    var body: some View {
        JSONTextEditor(
            title: "JSON Fallback",
            text: $text,
            errorMessage: errorMessage
        ) {
            do {
                let value = try HAJSONValue.parseObject(text)
                try draft.replace(with: value)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

private struct JSONTextEditor: View {
    let title: String
    @Binding var text: String
    let errorMessage: String?
    let save: () -> Void
    @State private var formatErrorMessage: String?

    var body: some View {
        ZStack {
            Color(red: 0.105, green: 0.11, blue: 0.12)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    HStack(spacing: 7) {
                        Image(systemName: "curlybraces")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.orange)

                        Text("JSON")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white.opacity(0.72))
                    }

                    Spacer()

                    Button {
                        formatDocument()
                    } label: {
                        Label("Format", systemImage: "text.alignleft")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.78))
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Indents and validates the configuration")
                }
                .padding(.horizontal, 16)
                .frame(height: 44)
                .background(Color.white.opacity(0.045))

                if let displayedError = errorMessage ?? formatErrorMessage {
                    Label(displayedError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.orange.opacity(0.10))
                }

                SyntaxHighlightedJSONEditor(text: $text)
                    .background(Color(red: 0.105, green: 0.11, blue: 0.12))
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(action: save) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .bold))
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.circle)
                .tint(.orange)
                .accessibilityLabel("Apply advanced configuration")
            }
        }
        .preferredColorScheme(.dark)
    }

    private func formatDocument() {
        do {
            text = try HAJSONValue.parseObject(text).prettyJSONString()
            formatErrorMessage = nil
        } catch {
            formatErrorMessage = error.localizedDescription
        }
    }
}

private struct SyntaxHighlightedJSONEditor: UIViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView()
        textView.delegate = context.coordinator
        textView.backgroundColor = .clear
        textView.font = UIFont.monospacedSystemFont(ofSize: 15, weight: .regular)
        textView.textColor = UIColor(white: 0.86, alpha: 1)
        textView.tintColor = .systemOrange
        textView.keyboardAppearance = .dark
        textView.autocorrectionType = .no
        textView.autocapitalizationType = .none
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.smartInsertDeleteType = .no
        textView.keyboardDismissMode = .interactive
        textView.contentInset = UIEdgeInsets(top: 16, left: 16, bottom: 32, right: 24)
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.textContainer.widthTracksTextView = false
        textView.textContainer.size = CGSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.alwaysBounceVertical = true
        textView.alwaysBounceHorizontal = true
        textView.showsHorizontalScrollIndicator = true
        textView.showsVerticalScrollIndicator = true
        textView.text = text
        context.coordinator.highlight(textView)
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        context.coordinator.parent = self
        if textView.text != text {
            let selection = textView.selectedRange
            textView.text = text
            textView.selectedRange = NSRange(
                location: min(selection.location, text.utf16.count),
                length: 0
            )
        }
        context.coordinator.highlight(textView)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: SyntaxHighlightedJSONEditor
        private var isHighlighting = false

        private static let stringExpression = try! NSRegularExpression(
            pattern: #""(?:\\.|[^"\\])*""#
        )
        private static let keyExpression = try! NSRegularExpression(
            pattern: #""(?:\\.|[^"\\])*"\s*(?=:)"#
        )
        private static let literalExpression = try! NSRegularExpression(
            pattern: #"\b(?:true|false|null)\b"#
        )
        private static let numberExpression = try! NSRegularExpression(
            pattern: #"-?\b\d+(?:\.\d+)?(?:[eE][+-]?\d+)?\b"#
        )
        private static let punctuationExpression = try! NSRegularExpression(
            pattern: #"[{}\[\],:]"#
        )

        init(_ parent: SyntaxHighlightedJSONEditor) {
            self.parent = parent
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !isHighlighting else { return }
            parent.text = textView.text
            highlight(textView)
        }

        func textView(
            _ textView: UITextView,
            shouldChangeTextIn range: NSRange,
            replacementText replacement: String
        ) -> Bool {
            guard replacement == "\n",
                  let swiftRange = Range(range, in: textView.text)
            else { return true }

            let beforeCursor = String(textView.text[..<swiftRange.lowerBound])
            let currentLine = beforeCursor.split(separator: "\n", omittingEmptySubsequences: false).last ?? ""
            let indentation = currentLine.prefix { $0 == " " || $0 == "\t" }
            let trimmed = currentLine.trimmingCharacters(in: .whitespaces)
            let extraIndent = (trimmed.hasSuffix("{") || trimmed.hasSuffix("[")) ? "  " : ""
            let insertion = "\n\(indentation)\(extraIndent)"

            guard let textRange = textView.textRange(from: range) else { return true }
            textView.replace(textRange, withText: insertion)
            textViewDidChange(textView)
            return false
        }

        func highlight(_ textView: UITextView) {
            guard !isHighlighting else { return }
            isHighlighting = true
            defer { isHighlighting = false }

            let selection = textView.selectedRange
            let fullRange = NSRange(location: 0, length: textView.textStorage.length)
            let baseFont = UIFont.monospacedSystemFont(ofSize: 15, weight: .regular)

            textView.textStorage.beginEditing()
            textView.textStorage.setAttributes(
                [
                    .font: baseFont,
                    .foregroundColor: UIColor(white: 0.86, alpha: 1)
                ],
                range: fullRange
            )

            Self.addColor(
                UIColor(red: 0.50, green: 0.79, blue: 0.98, alpha: 1),
                expression: Self.keyExpression,
                to: textView.textStorage,
                range: fullRange
            )
            Self.addColor(
                UIColor(red: 0.70, green: 0.86, blue: 0.58, alpha: 1),
                expression: Self.stringExpression,
                to: textView.textStorage,
                range: fullRange
            )
            Self.addColor(
                UIColor(red: 0.79, green: 0.62, blue: 0.96, alpha: 1),
                expression: Self.literalExpression,
                to: textView.textStorage,
                range: fullRange
            )
            Self.addColor(
                UIColor(red: 1.00, green: 0.69, blue: 0.39, alpha: 1),
                expression: Self.numberExpression,
                to: textView.textStorage,
                range: fullRange
            )
            Self.addColor(
                UIColor(white: 0.48, alpha: 1),
                expression: Self.punctuationExpression,
                to: textView.textStorage,
                range: fullRange
            )

            // Keys are also JSON strings, so apply their stronger blue last.
            Self.addColor(
                UIColor(red: 0.50, green: 0.79, blue: 0.98, alpha: 1),
                expression: Self.keyExpression,
                to: textView.textStorage,
                range: fullRange
            )
            textView.textStorage.endEditing()
            textView.selectedRange = selection
        }

        private static func addColor(
            _ color: UIColor,
            expression: NSRegularExpression,
            to storage: NSTextStorage,
            range: NSRange
        ) {
            let text = storage.string
            expression.enumerateMatches(in: text, range: range) { match, _, _ in
                guard let range = match?.range else { return }
                storage.addAttribute(.foregroundColor, value: color, range: range)
            }
        }
    }
}

private extension UITextView {
    func textRange(from nsRange: NSRange) -> UITextRange? {
        guard
            let start = position(from: beginningOfDocument, offset: nsRange.location),
            let end = position(from: start, offset: nsRange.length)
        else { return nil }
        return textRange(from: start, to: end)
    }
}
