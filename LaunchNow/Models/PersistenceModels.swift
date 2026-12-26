import Foundation
import SwiftData

// MARK: - Legacy Top-Level Order Model (preserved for seamless Data.store migration)
@Model
final class TopItemData {
    @Attribute(.unique) var id: String
    var kind: String                 // "app" | "folder" | "empty"
    var orderIndex: Int
    var appPath: String?
    var folderName: String?
    var appPaths: [String]
    var createdAt: Date
    var updatedAt: Date

    init(
        folderId: String,
        folderName: String,
        appPaths: [String],
        orderIndex: Int,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = folderId
        self.kind = "folder"
        self.orderIndex = orderIndex
        self.appPath = nil
        self.folderName = folderName
        self.appPaths = appPaths
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(
        appPath: String,
        orderIndex: Int,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = appPath
        self.kind = "app"
        self.orderIndex = orderIndex
        self.appPath = appPath
        self.folderName = nil
        self.appPaths = []
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(
        emptyId: String,
        orderIndex: Int,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = emptyId
        self.kind = "empty"
        self.orderIndex = orderIndex
        self.appPath = nil
        self.folderName = nil
        self.appPaths = []
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

// MARK: - Per-Page Slot Persistence Model (100% schema-compatible with existing Data.store)
@Model
final class PageEntryData {
    @Attribute(.unique) var slotId: String
    var pageIndex: Int
    var position: Int
    var kind: String          // "app" | "folder" | "empty"
    var appPath: String?
    var folderId: String?
    var folderName: String?
    var appPaths: [String]
    var createdAt: Date
    var updatedAt: Date

    init(
        slotId: String,
        pageIndex: Int,
        position: Int,
        kind: String,
        appPath: String? = nil,
        folderId: String? = nil,
        folderName: String? = nil,
        appPaths: [String] = [],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.slotId = slotId
        self.pageIndex = pageIndex
        self.position = position
        self.kind = kind
        self.appPath = appPath
        self.folderId = folderId
        self.folderName = folderName
        self.appPaths = appPaths
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}
