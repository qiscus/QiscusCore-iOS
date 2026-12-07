//
//  Room+CoreDataClass.swift
//  QiscusDatabase
//
//  Created by Qiscus on 12/09/18.
//  Copyright © 2018 Qiscus. All rights reserved.
//
//

import Foundation
import CoreData


public class Room: NSManagedObject {
    var qiscusCore : QiscusCore? = nil
    var qiscusDatabase : QiscusDatabase{
        get{
            //return QiscusDatabase.init(qiscusCore: self.qiscusCore!)
            return (qiscusCore?.initDB)!
        }
    }
}

extension Room {
    // create behaviour like active record
    func all() -> [Room] {
        let fetchRequest:NSFetchRequest<Room> = Room.fetchRequest()
        var results = [Room]()
        var resultsNullData = [Room]()
        
        do {
            results = try qiscusDatabase.persistenStore.context.fetch(fetchRequest)
            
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
            //
        }
        return results
    }
    
    func generate() -> Room {
        if #available(iOS 10.0, *) {
            let room = Room(context: qiscusDatabase.persistenStore.context)
            room.qiscusCore = self.qiscusCore
            return room
        } else {
            // Fallback on earlier versions
            let context = qiscusDatabase.persistenStore.context
            let description = NSEntityDescription.entity(forEntityName: "Room", in: context)
            let room = Room(entity: description!, insertInto: context)
            room.qiscusCore = self.qiscusCore
            return room
        }
//        self.qiscusCore!._roomPersistens = nil
//        return self.qiscusCore!.roomPersistens
    }
    
    func find(predicate: NSPredicate) -> [Room]? {
        let fetchRequest:NSFetchRequest<Room> = Room.fetchRequest()
        fetchRequest.predicate = predicate
        do {
            return try  self.qiscusDatabase.persistenStore.context.fetch(fetchRequest)
        } catch  {
            return nil
        }
    }
    
    func find(limit : Int, offset : Int) -> [Room]? {
        let fetchRequest:NSFetchRequest<Room> = Room.fetchRequest()
        fetchRequest.fetchLimit = limit
        fetchRequest.fetchOffset = offset
        // skip placeholder rows without id (e.g. the core's roomPersistens handle)
        fetchRequest.predicate = NSPredicate(format: "id != nil AND id != ''")
        fetchRequest.sortDescriptors = [NSSortDescriptor(keyPath: \Room.lastCommentId, ascending: false)]
        do {
            return try  self.qiscusDatabase.persistenStore.context.fetch(fetchRequest)
        } catch  {
            return nil
        }
    }
    
    /// Clear all member data
    func clear() {
        let context = qiscusDatabase.persistenStore.context
        context.perform {
            let fetchRequest: NSFetchRequest<NSFetchRequestResult> = Room.fetchRequest()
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
                self.qiscusCore?.qiscusLogger.errorPrint("Failed to clear Room data: \(error.localizedDescription)")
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
