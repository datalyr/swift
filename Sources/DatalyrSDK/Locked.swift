import Foundation

/// A property that several threads may read and change at the same time. Every access holds
/// the property's own lock, including a change in place (`list.append(x)`, `data.name = y`,
/// `count += 1`), so no change is lost. Two accesses in a row are two locks: use
/// `$property.withLock` when a decision and the change that follows belong together.
/// Never read the same property inside such a change: the lock is not re-entrant.
@propertyWrapper
internal final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(wrappedValue: Value) { value = wrappedValue }

    var wrappedValue: Value {
        get {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        _modify {
            lock.lock()
            defer { lock.unlock() }
            yield &value
        }
    }

    var projectedValue: Locked<Value> { self }

    func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
