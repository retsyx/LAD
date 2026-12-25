import Foundation

/// JSON that LAD writes again but did not make itself. Foundation reads a
/// number below the range of a double, such as -1e999, as an infinity, and
/// raises an exception Swift cannot catch when that is written.
enum CheckedJSON {
    /// The value of JSON that an agent wrote. `name` is what the agent knows it by.
    static func read(_ data: Data, named name: String) throws -> Any {
        let value: Any
        do { value = try JSONSerialization.jsonObject(with: data) }
        catch {
            let reason = (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? "It is not valid JSON."
            throw LADError.message("The \(name) cannot be read: "
                + reason.replacingOccurrences(of: "Number wound up as NaN", with: "A number is out of range or has too many digits"))
        }
        try check(value, named: name)
        return value
    }

    static func check(_ value: Any, named name: String) throws {
        // Foundation's own check is fast, but does not say what it found.
        guard !JSONSerialization.isValidJSONObject(value), let place = numberOutOfRange(in: value) else { return }
        throw LADError.message("The number at \(place.prefix(300)) in the \(name) is out of range.")
    }

    /// Where a value holds a number that is not finite, such as `tool.size[2]`.
    private static func numberOutOfRange(in value: Any) -> String? {
        if let object = value as? [String: Any] {
            for key in object.keys.sorted() {
                guard let place = numberOutOfRange(in: object[key]!) else { continue }
                return place.isEmpty || place.hasPrefix("[") ? key + place : "\(key).\(place)"
            }
        } else if let list = value as? [Any] {
            for (index, item) in list.enumerated() {
                guard let place = numberOutOfRange(in: item) else { continue }
                return "[\(index)]" + (place.isEmpty || place.hasPrefix("[") ? place : ".\(place)")
            }
        } else if let number = value as? NSNumber, !number.doubleValue.isFinite { return "" }
        return nil
    }
}
