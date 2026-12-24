import Foundation
import XCTest

final class TestPreferencesTests: XCTestCase {
    /// Every kind of value is kept, and none reaches preferences the system
    /// saves to a file or another test's.
    func testPreferencesStayInMemory() {
        let defaults = TestPreferences().defaults, other = TestPreferences().defaults
        let prefix = "TestPreferencesTests-\(UUID().uuidString)-"
        let file = URL(fileURLWithPath: "/tmp/Case.lad")
        defaults.set(true, forKey: prefix + "bool")
        defaults.set(7, forKey: prefix + "integer")
        defaults.set(Float(1.5), forKey: prefix + "float")
        defaults.set(2.25, forKey: prefix + "double")
        defaults.set("text", forKey: prefix + "string")
        defaults.set(Data([1, 2]), forKey: prefix + "data")
        defaults.set(["a", "b"], forKey: prefix + "strings")
        defaults.set(["key": 1], forKey: prefix + "dictionary")
        defaults.set(file, forKey: prefix + "url")

        XCTAssertTrue(defaults.bool(forKey: prefix + "bool"))
        XCTAssertEqual(defaults.integer(forKey: prefix + "integer"), 7)
        XCTAssertEqual(defaults.float(forKey: prefix + "float"), 1.5)
        XCTAssertEqual(defaults.double(forKey: prefix + "double"), 2.25)
        XCTAssertEqual(defaults.string(forKey: prefix + "string"), "text")
        XCTAssertEqual(defaults.data(forKey: prefix + "data"), Data([1, 2]))
        XCTAssertEqual(defaults.stringArray(forKey: prefix + "strings"), ["a", "b"])
        XCTAssertEqual(defaults.array(forKey: prefix + "strings") as? [String], ["a", "b"])
        XCTAssertEqual(defaults.dictionary(forKey: prefix + "dictionary") as? [String: Int], ["key": 1])
        XCTAssertEqual(defaults.url(forKey: prefix + "url")?.path, file.path)

        for kind in ["bool", "integer", "float", "double", "string", "data", "strings", "dictionary", "url"] {
            XCTAssertNotNil(defaults.object(forKey: prefix + kind), kind)
            XCTAssertNil(UserDefaults.standard.object(forKey: prefix + kind), kind)
            XCTAssertNil(other.object(forKey: prefix + kind), kind)
            defaults.removeObject(forKey: prefix + kind)
            XCTAssertNil(defaults.object(forKey: prefix + kind), kind)
        }
        XCTAssertFalse(defaults.bool(forKey: prefix + "bool"))
        XCTAssertEqual(defaults.integer(forKey: prefix + "integer"), 0)
    }
}
