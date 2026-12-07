//
//  Participant+CoreDataClass.swift
//  QiscusDatabase
//
//  Created by Qiscus on 12/09/18.
//  Copyright © 2018 Qiscus. All rights reserved.
//
//

import Foundation
import CoreData

public class Participant: NSManagedObject {
    var qiscusCore : QiscusCore? = nil
    var qiscusDatabase : QiscusDatabase{
        get{
            //return QiscusDatabase.init(qiscusCore: self.qiscusCore!)
             return (qiscusCore?.initDB)!
        }
    }
}

extension Participant {
    // create behaviour like active record
    func all() -> [Participant] {
        let fetchRequest:NSFetchRequest<Participant> = Participant.fetchRequest()
        var results = [Participant]()
        var resultsNullData = [Participant]()
        
        do {
            results = try  self.qiscusDatabase.persistenStore.context.fetch(fetchRequest)
            
            //check null data
            resultsNullData = results.filter{ $0.id == nil }
            
            if resultsNullData.count != 0{
                for i in resultsNullData{
                    //remove null data from sqlite
                    i.qiscusCore = self.qiscusCore
                    i.remove()
                }
            }
            
            results = results.filter{ $0.id != nil }
        } catch  {
           
        }
        return results
    }
    
    func generate() -> Participant {
        if #available(iOS 10.0, *) {
            let part = Participant(context: qiscusDatabase.persistenStore.context)
            part.qiscusCore = self.qiscusCore
            return part
        } else {
            // Fallback on earlier versions
            let context = qiscusDatabase.persistenStore.context
            let description = NSEntityDescription.entity(forEntityName: "Participant", in: context)
            let participant = Participant(entity: description!, insertInto: context)
            participant.qiscusCore = self.qiscusCore
            return participant
        }
//        self.qiscusCore!._participantPersistens = nil
//        return self.qiscusCore!.participantPersistens
    }
    
    func find(predicate: NSPredicate) -> [Participant]? {
//        PresistentStore.persistentContainer.performBackgroundTask { () in
//
//        }
        let fetchRequest:NSFetchRequest<Participant> = Participant.fetchRequest()
        fetchRequest.predicate = predicate
        do {
            return try  qiscusDatabase.persistenStore.context.fetch(fetchRequest)
        } catch  {
            return nil
        }
    }
    
    /// Clear all Participant data
    func clear() {
        let context = qiscusDatabase.persistenStore.context
        context.perform {
            let fetchRequest: NSFetchRequest<NSFetchRequestResult> = Participant.fetchRequest()
            let deleteRequest = NSBatchDeleteRequest(fetchRequest: fetchRequest)
            deleteRequest.resultType = .resultTypeObjectIDs

            do {
                let result = try context.execute(deleteRequest) as? NSBatchDeleteResult
                if let objectIDs = result?.result as? [NSManagedObjectID] {
                    let changes: [AnyHashable: Any] = [NSDeletedObjectsKey: objectIDs]
                    NSManagedObjectContext.mergeChanges(
                        fromRemoteContextSave: changes,
                        into: [context]
                    )
                }
                try context.save()
            } catch {
                self.qiscusCore?.qiscusLogger.errorPrint("Failed to clear Participant data: \(error.localizedDescription)")
            }
        }
    }
    
    // non static
     func remove() {
        let context = qiscusDatabase.persistenStore.context
        // delete now (inline on main) so a fetch right after does not see it; save async
        context.performAndWait {
            context.delete(self)
        }
        self.save()
    }
    
     func update() {
        self.save()
    }
    
     func save() {
        qiscusDatabase.save()
    }
}
