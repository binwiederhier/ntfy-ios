import CoreData
import Foundation
import Testing
@testable import ntfy

/// Existing users have stores written with older model versions. If one fails to load, Store only logs it and the
/// app runs with no data, so every shipped version must migrate to the current one.
struct ModelMigrationTests {
    /// Every earlier model version a build may have written (released or from main). When adding a model version,
    /// add the previous current one here.
    static let shippedVersions = ["Model", "Model 2", "Model 3", "Model 4"]

    /// Loaded once and stripped of their subclasses before any store uses them: a second model claiming Subscription
    /// etc. would confuse Store's entity lookups. The current version is always Store.model, never a second load.
    private static let oldVersions: [String: NSManagedObjectModel] = {
        var models: [String: NSManagedObjectModel] = [:]
        for name in shippedVersions {
            guard let url = Bundle(for: Store.self).url(forResource: Store.modelName, withExtension: "momd")?
                .appendingPathComponent("\(name).mom"),
                  let model = NSManagedObjectModel(contentsOf: url) else {
                continue
            }
            for entity in model.entities {
                entity.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
            }
            models[name] = model
        }
        return models
    }()

    private func openStore(at url: URL, model: NSManagedObjectModel) throws -> NSPersistentContainer {
        let container = NSPersistentContainer(name: Store.modelName, managedObjectModel: model)
        container.persistentStoreDescriptions = [NSPersistentStoreDescription(url: url)]
        var loadError: Error?
        container.loadPersistentStores { _, error in loadError = error }
        if let loadError {
            throw loadError
        }
        return container
    }

    @Test(arguments: [
        ("Model", "customDisplayName"),
        ("Model", "criticalAlerts"),
        ("Model 2", "criticalAlerts")
    ])
    func oldVersionLacksLaterAttribute(version: String, attribute: String) throws {
        let model = try #require(Self.oldVersions[version])
        #expect(model.entitiesByName["Subscription"]?.attributesByName[attribute] == nil)
    }

    @Test(arguments: ["customDisplayName", "criticalAlerts"])
    func currentVersionHasAttribute(attribute: String) {
        #expect(Store.model.entitiesByName["Subscription"]?.attributesByName[attribute] != nil)
    }

    /// Runs the same inferred (lightweight) migration the app relies on, with the source model passed in explicitly.
    /// Automatic migration would load Model.mom from the bundle, briefly confusing entity lookups in parallel tests.
    @Test(arguments: shippedVersions)
    func storeFromShippedVersionMigratesToCurrent(version: String) throws {
        let first = try #require(Self.oldVersions[version])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldUrl = directory.appendingPathComponent("old.sqlite")
        let migratedUrl = directory.appendingPathComponent("migrated.sqlite")

        let old = try openStore(at: oldUrl, model: first)
        let subscription = NSEntityDescription.insertNewObject(forEntityName: "Subscription", into: old.viewContext)
        subscription.setValue("https://ntfy.sh", forKey: "baseUrl")
        subscription.setValue("garage", forKey: "topic")
        let notification = NSEntityDescription.insertNewObject(forEntityName: "Notification", into: old.viewContext)
        notification.setValue("migrate-me", forKey: "id")
        notification.setValue("hello", forKey: "message")
        notification.setValue(Int64(1653048956), forKey: "time")
        try old.viewContext.save()
        for store in old.persistentStoreCoordinator.persistentStores {
            try old.persistentStoreCoordinator.remove(store)
        }

        let mapping = try NSMappingModel.inferredMappingModel(forSourceModel: first, destinationModel: Store.model)
        try NSMigrationManager(sourceModel: first, destinationModel: Store.model).migrateStore(
            from: oldUrl, sourceType: NSSQLiteStoreType, options: nil, with: mapping,
            toDestinationURL: migratedUrl, destinationType: NSSQLiteStoreType, destinationOptions: nil
        )

        let migrated = try openStore(at: migratedUrl, model: Store.model)
        let rows = try migrated.viewContext.fetch(NSFetchRequest<NSManagedObject>(entityName: "Subscription"))
        #expect(rows.count == 1)
        #expect(rows.first?.value(forKey: "topic") as? String == "garage")
        #expect(rows.first?.value(forKey: "customDisplayName") == nil)
        #expect(rows.first?.value(forKey: "criticalAlerts") as? Int16 == CriticalAlertsSetting.useGlobal.rawValue)

        let migratedNotifications = try migrated.viewContext.fetch(NSFetchRequest<NSManagedObject>(entityName: "Notification"))
        #expect(migratedNotifications.count == 1)
        #expect((migratedNotifications.first?.value(forKey: "unread") as? NSNumber)?.boolValue == false)

        let deleted = NSEntityDescription.insertNewObject(forEntityName: "DeletedNotification", into: migrated.viewContext)
        deleted.setValue("m1", forKey: "id")
        deleted.setValue(Int64(5), forKey: "time")
        deleted.setValue(rows.first, forKey: "subscription")
        try migrated.viewContext.save()
    }
}
