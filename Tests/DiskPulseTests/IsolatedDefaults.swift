import XCTest

extension XCTestCase {
    /// Parallel XCTest workers share the standard preferences domain.
    func isolatedDefaults() -> UserDefaults {
        let name = "DiskPulseTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        }
        return defaults
    }
}
