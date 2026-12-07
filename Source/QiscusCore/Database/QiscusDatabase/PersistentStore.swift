//
//  PersistentStore.swift
//  QiscusDatabase
//
//  Created by Qiscus on 12/09/18.
//  Copyright © 2018 Qiscus. All rights reserved.
//

import CoreData

let DB_NAME = "Qiscus"

class PresistentStore {
    let dbName  = "Qiscus"
    var qiscusCore : QiscusCore? = nil
    
    // MARK: Core Data stack
    init(qiscusCore : QiscusCore) {
        self.qiscusCore = qiscusCore
    }
    
    var context:NSManagedObjectContext {
        if #available(iOS 10.0, *) {
            return persistentContainer.viewContext
        } else {
            // Fallback on earlier versions
            let context = modelContext()
            context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
            return context
        }
    }
    
    
    @available(iOS 10.0, *)
    var persistentContainer: NSPersistentContainer {
        get{
            if self.qiscusCore!._persistentContainer == nil{
                var modelURL = QiscusCore.bundle.url(forResource: "\(DB_NAME)", withExtension: "momd")!
                 modelURL.appendPathComponent("Qiscus.mom")
                 let container = NSPersistentContainer.init(name: "\(DB_NAME)_\(qiscusCore!.appID)", managedObjectModel: NSManagedObjectModel(contentsOf: modelURL)!)
                
                container.persistentStoreDescriptions.first?.shouldMigrateStoreAutomatically = true
                container.persistentStoreDescriptions.first?.shouldInferMappingModelAutomatically = true
                
                 container.loadPersistentStores(completionHandler: { (storeDescription, error) in
                     container.viewContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
                     
                     // Auto merge changes saved by other contexts of this container
                     container.viewContext.automaticallyMergesChangesFromParent = true
                     
                     if let error = error as NSError? {
                         print("Unresolved error \(error.localizedDescription), \(error.userInfo)")
                     }
                 })
                 
                 // Merge saves of THIS container's other contexts into its viewContext.
                 // Runs once per container (it is cached per core below); several
                 // cores live in one process, so saves from other containers are ignored.
                 NotificationCenter.default.addObserver(
                     forName: .NSManagedObjectContextDidSave,
                     object: nil,
                     queue: nil
                 ) { [weak container] notification in
                     guard let container = container,
                           let context = notification.object as? NSManagedObjectContext,
                           context !== container.viewContext,
                           context.persistentStoreCoordinator === container.persistentStoreCoordinator else { return }
                     
                     container.viewContext.perform {
                         container.viewContext.mergeChanges(fromContextDidSave: notification)
                     }
                 }
                 
                 self.qiscusCore!._persistentContainer = container
                return self.qiscusCore!._persistentContainer!
            }else{
                return self.qiscusCore!._persistentContainer!
            }
        }
    }

    // iOS 9 and below
    var applicationDocumentsDirectory: URL {
        get{
            let urls = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
            return urls[urls.count-1]
        }
        
    }
    
    var _model: NSManagedObjectModel?
    
    private var managedObjectModel: NSManagedObjectModel{
        get{
            if _model == nil {
                // The managed object model for the application. This property is not optional. It is a fatal error for the application not to be able to find and load its model.
                let modelURL = QiscusCore.bundle.url(forResource: "\(DB_NAME)_\(qiscusCore!.appID)", withExtension: "momd")!
                _model = NSManagedObjectModel(contentsOf: modelURL)!
            }
            return _model!
        }
    }
    
    var persistentStoreCoordinator: NSPersistentStoreCoordinator {
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: managedObjectModel)
//        let modelURL = QiscusCore.bundle.url(forResource: DB_NAME, withExtension: "momd")!
        let modelURL = applicationDocumentsDirectory.appendingPathComponent("\(DB_NAME)_\(qiscusCore!.appID).sqlite")
        var failureReason = "There was an error creating or loading the application's saved data."
        do {
            try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: modelURL, options: nil)
        } catch {
            // Report any error we got.
            var dict = [String: AnyObject]()
            dict[NSLocalizedDescriptionKey] = "Failed to initialize the application's saved data" as AnyObject?
            dict[NSLocalizedFailureReasonErrorKey] = failureReason as AnyObject?
            
            dict[NSUnderlyingErrorKey] = error as NSError
            let wrappedError = NSError(domain: "YOUR_ERROR_DOMAIN", code: 9999, userInfo: dict)
            NSLog("Unresolved error \(wrappedError), \(wrappedError.userInfo)")
            abort()
        }
        
        return coordinator
    }
    
    var _modelContext: NSManagedObjectContext?
    
    func modelContext() -> NSManagedObjectContext {
        if _modelContext == nil {
            let coordinator = persistentStoreCoordinator
            var managedObjectContext = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
            managedObjectContext.persistentStoreCoordinator = coordinator
            _modelContext = managedObjectContext
        }
        return _modelContext!
    }
    
//    var managedObjectContext: NSManagedObjectContext {
//        let coordinator = persistentStoreCoordinator
//        var managedObjectContext = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
//        managedObjectContext.persistentStoreCoordinator = coordinator
//        return managedObjectContext
//    }
//
    // MARK: Core Data Saving support
    func saveContext() {
        let context = self.context
        let logger = qiscusCore?.qiscusLogger
        context.perform {
            guard context.hasChanges else {
                return
            }
            
            do {
                // 1. Process pending changes first
                context.processPendingChanges()
                
                // 2. Validate all objects before save
                try PresistentStore.validateAllObjects(in: context, logger: logger)
                
                // 3. Clean up relationships
                PresistentStore.cleanupRelationships(in: context, logger: logger)
                
                // 4. Process again after cleanup
                context.processPendingChanges()
                
                // 5. Save
                try context.save()
                
            } catch let validationError as NSError where validationError.domain == NSCocoaErrorDomain {
                PresistentStore.handleValidationError(validationError, in: context, logger: logger)
            } catch let error as NSError {
                PresistentStore.handleSaveError(error, in: context, logger: logger)
            }
        }
    }
    
    /// Validate inserted/updated objects. Must run on the context queue.
    private static func validateAllObjects(in context: NSManagedObjectContext, logger: QiscusLogger?) throws {
        let allObjects = context.insertedObjects
            .union(context.updatedObjects)
            .union(context.deletedObjects)
        
        var validationErrors: [Error] = []
        
        for object in allObjects {
            guard !object.isFault, !object.isDeleted else { continue }
            
            do {
                try object.validateForUpdate()
            } catch let error as NSError {
                logger?.errorPrint("Validation failed for \(object.entity.name ?? "unknown"): \(error)")
                validationErrors.append(error)
                
                if error.code == NSValidationMissingMandatoryPropertyError,
                   let key = error.userInfo[NSValidationKeyErrorKey] as? String {
                    logger?.errorPrint("  Missing required property: \(key)")
                }
            }
        }
        
        if let firstError = validationErrors.first {
            throw firstError
        }
    }
    
    /// Drop deleted/detached objects from relationships. Must run on the context queue.
    private static func cleanupRelationships(in context: NSManagedObjectContext, logger: QiscusLogger?) {
        let allObjects = context.insertedObjects.union(context.updatedObjects)
        
        for object in allObjects {
            guard !object.isFault, !object.isDeleted else { continue }
            
            let entity = object.entity
            
            // to-many relationships
            for (name, relationship) in entity.relationshipsByName where relationship.isToMany {
                guard let relatedSet = object.value(forKey: name) as? NSSet else {
                    continue
                }
                
                let validObjects = relatedSet.filter { obj in
                    guard let managedObj = obj as? NSManagedObject else { return false }
                    return !managedObj.isDeleted && managedObj.managedObjectContext != nil
                }
                
                if validObjects.count != relatedSet.count {
                    logger?.debugPrint("Cleaned relationship '\(name)' in \(entity.name ?? "unknown")")
                    object.setValue(NSSet(array: Array(validObjects)), forKey: name)
                }
            }
            
            // to-one relationships
            for (name, relationship) in entity.relationshipsByName where !relationship.isToMany {
                guard let relatedObject = object.value(forKey: name) as? NSManagedObject else { continue }
                
                if relatedObject.isDeleted || relatedObject.managedObjectContext == nil {
                    logger?.debugPrint("Removed invalid relationship '\(name)' in \(entity.name ?? "unknown")")
                    object.setValue(nil, forKey: name)
                }
            }
        }
    }
    
    private static func handleValidationError(_ error: NSError, in context: NSManagedObjectContext, logger: QiscusLogger?) {
        logger?.errorPrint("Validation error: \(error)")
        logger?.errorPrint("Error code: \(error.code)")
        
        if let object = error.userInfo[NSValidationObjectErrorKey] as? NSManagedObject {
            logger?.errorPrint("Failed object: \(object.entity.name ?? "unknown")")
        }
        if let key = error.userInfo[NSValidationKeyErrorKey] as? String {
            logger?.errorPrint("Failed property: \(key)")
        }
        if let value = error.userInfo[NSValidationValueErrorKey] {
            logger?.errorPrint("Failed value: \(value)")
        }
        
        recoverFromSaveError(error, in: context, logger: logger)
    }
    
    /// Only the objects that failed are refreshed (their unsaved changes dropped) and the save
    /// is tried once more, so one bad object does not throw away every other pending change
    /// of the shared viewContext. Falls back to a rollback when they cannot be identified.
    private static func recoverFromSaveError(_ error: NSError, in context: NSManagedObjectContext, logger: QiscusLogger?) {
        var failed = [NSManagedObject]()
        if let object = error.userInfo[NSValidationObjectErrorKey] as? NSManagedObject {
            failed.append(object)
        }
        if let detailedErrors = error.userInfo[NSDetailedErrorsKey] as? [NSError] {
            for detail in detailedErrors {
                if let object = detail.userInfo[NSValidationObjectErrorKey] as? NSManagedObject {
                    failed.append(object)
                }
            }
        }
        if !failed.isEmpty {
            failed.forEach { object in
                if object.isInserted {
                    // refresh does not drop a new object: delete it instead
                    context.delete(object)
                } else {
                    context.refresh(object, mergeChanges: false)
                }
            }
            do {
                try context.save()
                return
            } catch {
                logger?.errorPrint("Save retry failed: \(error)")
            }
        }
        context.rollback()
        context.refreshAllObjects()
    }
    
    private static func handleSaveError(_ error: NSError, in context: NSManagedObjectContext, logger: QiscusLogger?) {
        logger?.errorPrint("Save error: \(error)")
        logger?.errorPrint("Error domain: \(error.domain)")
        logger?.errorPrint("Error code: \(error.code)")
        logger?.errorPrint("Error description: \(error.localizedDescription)")
        
        if let detailedErrors = error.userInfo[NSDetailedErrorsKey] as? [NSError] {
            for (index, detailError) in detailedErrors.enumerated() {
                logger?.errorPrint("Detailed error \(index): \(detailError)")
                if detailError.code == NSValidationMultipleErrorsError {
                    logger?.errorPrint("  Multiple validation errors")
                } else if detailError.code == NSManagedObjectConstraintMergeError {
                    logger?.errorPrint("  Constraint merge conflict")
                }
            }
        }
        
        recoverFromSaveError(error, in: context, logger: logger)
    }
    
    /// Deletes the Room / Participant / Message rows of this core's store before it returns
    /// (batch delete merged into the viewContext). Messages not sent yet (sending, pending,
    /// failed) are kept: they are the outbox. Used by the periodic local db clear at setup,
    /// which runs right before loadData() fills the caches from the db.
    /// Returns false when a delete failed.
    @discardableResult
    func clearAllAndWait() -> Bool {
        guard #available(iOS 10.0, *) else { return false }
        let context = persistentContainer.viewContext
        let logger = qiscusCore?.qiscusLogger
        let outbox = [QMessageStatus.sending, .pending, .failed].map { $0.rawValue }
        var succeeded = true
        context.performAndWait {
            for entity in ["Message", "Participant", "Room"] {
                let fetch = NSFetchRequest<NSFetchRequestResult>(entityName: entity)
                if entity == "Message" {
                    fetch.predicate = NSPredicate(format: "NOT (status IN %@)", outbox)
                }
                let request = NSBatchDeleteRequest(fetchRequest: fetch)
                request.resultType = .resultTypeObjectIDs
                do {
                    let result = try context.execute(request) as? NSBatchDeleteResult
                    if let objectIDs = result?.result as? [NSManagedObjectID] {
                        NSManagedObjectContext.mergeChanges(fromRemoteContextSave: [NSDeletedObjectsKey: objectIDs],
                                                            into: [context])
                    }
                } catch {
                    succeeded = false
                    logger?.errorPrint("Failed to clear \(entity): \(error.localizedDescription)")
                }
            }
        }
        return succeeded
    }
    
    func clear() {
        guard #available(iOS 10.0, *) else { return }
        let container = persistentContainer
        let logger = qiscusCore?.qiscusLogger
        let backgroundContext = container.newBackgroundContext()
        backgroundContext.perform {
            do {
                // 1. Fetch and delete all Room
                let roomFetch: NSFetchRequest<Room> = Room.fetchRequest()
                let rooms = try backgroundContext.fetch(roomFetch)
                for room in rooms {
                    backgroundContext.delete(room)
                }
                
                // 2. Fetch and delete all Participant
                let participantFetch: NSFetchRequest<Participant> = Participant.fetchRequest()
                let participants = try backgroundContext.fetch(participantFetch)
                for participant in participants {
                    backgroundContext.delete(participant)
                }
                
                // 3. Fetch and delete remaining Message
                let messageFetch: NSFetchRequest<Message> = Message.fetchRequest()
                let messages = try backgroundContext.fetch(messageFetch)
                for message in messages {
                    backgroundContext.delete(message)
                }
                
                // 4. Save
                try backgroundContext.save()
                
                // 5. Refresh view context
                DispatchQueue.main.async {
                    container.viewContext.refreshAllObjects()
                    logger?.debugPrint("All data cleared successfully")
                }
                
            } catch {
                logger?.errorPrint("Failed to clear data: \(error)")
                backgroundContext.rollback()
            }
        }
    }
}

extension NSManagedObject {
    convenience init(context: NSManagedObjectContext) {
        let name = String(describing: type(of: self))
        let entity = NSEntityDescription.entity(forEntityName: name, in: context)!
        self.init(entity: entity, insertInto: context)
    }

}
