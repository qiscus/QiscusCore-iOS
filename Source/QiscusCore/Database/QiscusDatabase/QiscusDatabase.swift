//
//  QiscusDatabase.swift
//  QiscusDatabase
//
//  Created by Qiscus on 12/09/18.
//  Copyright © 2018 Qiscus. All rights reserved.
//

import Foundation
import CoreData

class QiscusDatabase {
    var qiscusCore : QiscusCore? = nil
    class var bundle:Bundle{
        get{
            return QiscusCore.bundle
        }
    }
    
    init(qiscusCore : QiscusCore){
        self.qiscusCore = qiscusCore
    }
    
    var persistenStore : PresistentStore{
        get{
            let persistent = PresistentStore.init(qiscusCore: self.qiscusCore!)
            return persistent
        }
       
    }
//
//    var context: ManagedObjectContext {
//        get{
//            return self.persistenStore.context
//        }
//
//    }
   
    func save() {
        persistenStore.saveContext()
    }
    
    /// Remove all data from db
    func clear() {
        persistenStore.clear()
    }
    
    /// Batch delete all Message rows on a background context of this core's
    /// container, then merge the deleted IDs into the viewContext on main.
    func clearAllMessage() {
        guard #available(iOS 10.0, *) else { return }
        let container = persistenStore.persistentContainer
        let logger = qiscusCore?.qiscusLogger
        let backgroundContext = container.newBackgroundContext()
        backgroundContext.perform {
            let fetchRequest: NSFetchRequest<NSFetchRequestResult> = Message.fetchRequest()
            let deleteRequest = NSBatchDeleteRequest(fetchRequest: fetchRequest)
            deleteRequest.resultType = .resultTypeObjectIDs

            do {
                let result = try backgroundContext.execute(deleteRequest) as? NSBatchDeleteResult
                try backgroundContext.save()

                if let objectIDs = result?.result as? [NSManagedObjectID] {
                    DispatchQueue.main.async {
                        let changes: [AnyHashable: Any] = [NSDeletedObjectsKey: objectIDs]
                        NSManagedObjectContext.mergeChanges(
                            fromRemoteContextSave: changes,
                            into: [container.viewContext]
                        )
                        container.viewContext.refreshAllObjects()
                    }
                }
                logger?.debugPrint("Batch delete Message completed")
            } catch {
                logger?.errorPrint("Failed to clear Message data: \(error.localizedDescription)")
                backgroundContext.rollback()
            }
        }
    }
}
