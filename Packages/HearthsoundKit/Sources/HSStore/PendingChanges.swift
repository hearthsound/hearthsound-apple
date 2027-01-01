// SPDX-License-Identifier: MPL-2.0
// PendingChanges: the library store's offline writes to likes, ratings, library membership and picks.
import Foundation
import GRDB
import HSModel
import HSTransport

/// One like, rating or library change that still has to reach the server.
package struct PendingChange: Equatable, Sendable {
    /// The entity's client id.
    package let entityID: String
    /// The changed aspect: `like`, `rating` or `library`.
    package let aspect: String
    /// The wanted value: `like`/`dislike`/`none`, a rating from 0 to 5, or `1`/`0`.
    package let value: String
    /// The value the server last confirmed, in the same words as the value.
    package let previous: String?
    /// When the change was made, in unix milliseconds.
    package let changedAt: Int64
    /// Whether the server confirmed the change and its row waits for running reads to end.
    package let isSent: Bool

    /// Creates a pending change.
    ///
    /// - Parameters:
    ///   - entityID: The entity's client id.
    ///   - aspect: The changed aspect.
    ///   - value: The wanted value.
    ///   - previous: The value the server last confirmed.
    ///   - changedAt: When the change was made, in unix milliseconds.
    ///   - isSent: Whether the server confirmed the change.
    package init(
        entityID: String,
        aspect: String,
        value: String,
        previous: String?,
        changedAt: Int64,
        isSent: Bool = false
    ) {
        self.entityID = entityID
        self.aspect = aspect
        self.value = value
        self.previous = previous
        self.changedAt = changedAt
        self.isSent = isSent
    }
}

/// A list or station picked while offline, waiting to be sent as a recent item.
package struct PendingPick: Equatable, Sendable, Identifiable {
    /// The row's number, oldest first.
    package let id: Int64
    /// The picked source's stored word.
    package let source: String

    /// Creates a pending pick.
    ///
    /// - Parameters:
    ///   - id: The row's number.
    ///   - source: The picked source's stored word.
    package init(id: Int64, source: String) {
        self.id = id
        self.source = source
    }
}

extension LibraryStore {
    /// Throws when the store was closed by sign-out.
    private func requireOpen() throws {
        if lifecycle.isClosed { throw HSError.cancelled }
    }

    /// Every pending like, rating and library change, oldest first.
    ///
    /// - Returns: The rows.
    /// - Throws: `HSError.cancelled` when the store is closed, or a database error.
    package func pendingChanges() throws -> [PendingChange] {
        try requireOpen()
        return try writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT entityID, aspect, value, previous, changedAt, isSent
                    FROM pendingChange ORDER BY changedAt, entityID, aspect
                    """
            ).map { row in
                PendingChange(
                    entityID: row["entityID"],
                    aspect: row["aspect"],
                    value: row["value"],
                    previous: row["previous"],
                    changedAt: row["changedAt"],
                    isSent: row["isSent"]
                )
            }
        }
    }

    /// Saves or replaces one pending change.
    ///
    /// - Parameter change: The change to store.
    /// - Throws: `HSError.cancelled` when the store is closed, or a database error.
    package func savePending(_ change: PendingChange) async throws {
        try requireOpen()
        try await writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO pendingChange (entityID, aspect, value, previous, changedAt, isSent)
                    VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(entityID, aspect) DO UPDATE SET
                        value = excluded.value,
                        previous = excluded.previous,
                        changedAt = excluded.changedAt,
                        isSent = excluded.isSent
                    """,
                arguments: [
                    change.entityID,
                    change.aspect,
                    change.value,
                    change.previous,
                    change.changedAt,
                    change.isSent,
                ]
            )
        }
    }

    /// Marks one pending change as confirmed by the server.
    ///
    /// - Parameters:
    ///   - entityID: The entity's client id.
    ///   - aspect: The changed aspect.
    ///   - changedAt: The change's time; a newer change is left alone.
    /// - Throws: `HSError.cancelled` when the store is closed, or a database error.
    package func markSent(entityID: String, aspect: String, changedAt: Int64) async throws {
        try requireOpen()
        try await writer.write { db in
            try db.execute(
                sql: """
                    UPDATE pendingChange SET isSent = 1
                    WHERE entityID = ? AND aspect = ? AND changedAt = ?
                    """,
                arguments: [entityID, aspect, changedAt]
            )
        }
    }

    /// Removes one pending change, only when its time still matches.
    ///
    /// - Parameters:
    ///   - entityID: The entity's client id.
    ///   - aspect: The changed aspect.
    ///   - changedAt: The change's time.
    /// - Throws: `HSError.cancelled` when the store is closed, or a database error.
    package func removePending(entityID: String, aspect: String, changedAt: Int64) async throws {
        try requireOpen()
        try await writer.write { db in
            try db.execute(
                sql: """
                    DELETE FROM pendingChange
                    WHERE entityID = ? AND aspect = ? AND changedAt = ?
                    """,
                arguments: [entityID, aspect, changedAt]
            )
        }
    }

    /// Every pending pick, oldest first.
    ///
    /// - Returns: The rows.
    /// - Throws: `HSError.cancelled` when the store is closed, or a database error.
    package func pendingPicks() throws -> [PendingPick] {
        try requireOpen()
        return try writer.read { db in
            try Row.fetchAll(db, sql: "SELECT id, source FROM pendingPick ORDER BY id")
                .map { PendingPick(id: $0["id"], source: $0["source"]) }
        }
    }

    /// Saves one pending pick and keeps only the newest twenty.
    ///
    /// - Parameter source: The picked source's stored word.
    /// - Throws: `HSError.cancelled` when the store is closed, or a database error.
    package func savePendingPick(source: String) async throws {
        try requireOpen()
        try await writer.write { db in
            try db.execute(sql: "INSERT INTO pendingPick (source) VALUES (?)", arguments: [source])
            try db.execute(
                sql: """
                    DELETE FROM pendingPick WHERE id NOT IN
                        (SELECT id FROM pendingPick ORDER BY id DESC LIMIT 20)
                    """
            )
        }
    }

    /// Removes one pending pick.
    ///
    /// - Parameter id: The row's number.
    /// - Throws: `HSError.cancelled` when the store is closed, or a database error.
    package func removePendingPick(id: Int64) async throws {
        try requireOpen()
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM pendingPick WHERE id = ?", arguments: [id])
        }
    }
}
