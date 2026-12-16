import Foundation
import SwiftData

enum PromptDockSchemaV1: VersionedSchema {
    static let versionIdentifier = Schema.Version(1, 0, 0)

    static var models: [any PersistentModel.Type] {
        [Prompt.self, PromptCategory.self]
    }
}

enum PromptDockSchemaV2: VersionedSchema {
    static let versionIdentifier = Schema.Version(2, 0, 0)

    static var models: [any PersistentModel.Type] {
        [
            Prompt.self,
            PromptCategory.self,
            PromptVersion.self,
            PromptTag.self,
            SmartCollection.self,
            TemplateVariableDefinition.self
        ]
    }
}

#if PROMPTDOCK_CLOUD_DIRECT
enum PromptDockSchemaV3: VersionedSchema {
    static let versionIdentifier = Schema.Version(3, 0, 0)

    static var models: [any PersistentModel.Type] {
        PromptDockSchemaV2.models + [ProbeJournal.self]
    }
}
#endif

enum PromptDockMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] {
        let versions: [any VersionedSchema.Type] = [PromptDockSchemaV1.self, PromptDockSchemaV2.self]
        #if PROMPTDOCK_CLOUD_DIRECT
        return versions + [PromptDockSchemaV3.self]
        #else
        return versions
        #endif
    }

    static var stages: [MigrationStage] {
        let migrations: [MigrationStage] = [
            .lightweight(
                fromVersion: PromptDockSchemaV1.self,
                toVersion: PromptDockSchemaV2.self
            )
        ]
        #if PROMPTDOCK_CLOUD_DIRECT
        return migrations + [.lightweight(fromVersion: PromptDockSchemaV2.self, toVersion: PromptDockSchemaV3.self)]
        #else
        return migrations
        #endif
    }
}

enum DataService {
    enum LibraryLocation {
        case applicationGroup
        case privateTrial(applicationSupport: URL)

        static var current: Self {
            #if PD_MAIN_LAB
            return .privateTrial(applicationSupport: URL.applicationSupportDirectory.appendingPathComponent(MainLabScope.directoryName))
            #elseif PROMPTDOCK_AD_HOC_TRIAL
            return .privateTrial(applicationSupport: .applicationSupportDirectory)
            #else
            return .applicationGroup
            #endif
        }
    }

    static func makeModelContainer(
        isStoredInMemoryOnly: Bool = false,
        storeURL: URL? = nil,
        libraryLocation: LibraryLocation = .current
    ) throws -> ModelContainer {
        #if OFFLINE_APP
        Audit.hit("actual.open")
        #endif
        #if PD_MAIN_LAB
        try MainLabScope.validate()
        guard case .privateTrial(let base) = libraryLocation, storeURL == nil,
              base == URL.applicationSupportDirectory.appendingPathComponent(MainLabScope.directoryName) else {
            throw CocoaError(.fileReadNoPermission)
        }
        #endif
        #if PROMPTDOCK_CLOUD_DIRECT
        let schema = Schema(versionedSchema: PromptDockSchemaV3.self)
        #else
        let schema = Schema(versionedSchema: PromptDockSchemaV2.self)
        #endif
        let configuration: ModelConfiguration
        if let storeURL {
            configuration = ModelConfiguration(
                "PromptDock",
                schema: schema,
                url: storeURL
            )
        } else if isStoredInMemoryOnly {
            configuration = ModelConfiguration(
                schema: schema,
                isStoredInMemoryOnly: true
            )
        } else {
            let storeURL = try persistentStoreURL(for: libraryLocation)
            switch libraryLocation {
            case .applicationGroup:
                configuration = ModelConfiguration(
                    "PromptDock",
                    schema: schema,
                    url: storeURL
                )
            case .privateTrial:
                configuration = ModelConfiguration(
                    "PromptDockTrial",
                    schema: schema,
                    url: storeURL,
                    cloudKitDatabase: .none
                )
            }
        }

        return try ModelContainer(
            for: schema,
            migrationPlan: PromptDockMigrationPlan.self,
            configurations: [configuration]
        )
    }

    static func dataDirectoryURLIfAvailable(
        for libraryLocation: LibraryLocation = .current
    ) -> URL? {
        if case .privateTrial(let applicationSupport) = libraryLocation {
            return applicationSupport
                .appendingPathComponent("PromptDock Trial", isDirectory: true)
        }

        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier:
                WidgetSharedStore.appGroupIdentifier
        ) else {
            return nil
        }
        return containerURL
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
    }

    private static func persistentStoreURL(
        for libraryLocation: LibraryLocation
    ) throws -> URL {
        guard let applicationSupportURL = dataDirectoryURLIfAvailable(for: libraryLocation) else {
            throw CocoaError(
                .fileNoSuchFile,
                userInfo: [
                    NSFilePathErrorKey: WidgetSharedStore.appGroupIdentifier
                ]
            )
        }

        try FileManager.default.createDirectory(
            at: applicationSupportURL,
            withIntermediateDirectories: true
        )

        return applicationSupportURL
            .appendingPathComponent("default.store", isDirectory: false)
    }
}
