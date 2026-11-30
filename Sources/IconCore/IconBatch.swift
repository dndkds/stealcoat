import Foundation

public struct BatchOutcome: Identifiable {
    public let app: InstalledApp
    public let result: Result<Void, Error>
    public var id: String { app.id }

    public init(app: InstalledApp, result: Result<Void, Error>) {
        self.app = app
        self.result = result
    }
}

public extension IconStore {
    func applyBatch(_ assignments: [Assignment], didProcess: ((BatchOutcome) -> Void)? = nil) -> [BatchOutcome] {
        assignments.map { row in
            let result = Result {
                guard let image = row.image else { throw IconError.invalidImage }
                try apply(image, to: row.app)
            }
            let outcome = BatchOutcome(app: row.app, result: result)
            didProcess?(outcome)
            return outcome
        }
    }

    func restoreBatch(_ apps: [InstalledApp], didProcess: ((BatchOutcome) -> Void)? = nil) -> [BatchOutcome] {
        apps.map { app in
            let outcome = BatchOutcome(app: app, result: Result { try restore(app) })
            didProcess?(outcome)
            return outcome
        }
    }
}
