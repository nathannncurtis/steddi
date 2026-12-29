import Foundation

struct BinaryHeap<Priority: Comparable> {

    private struct Element {
        var id: Int
        var priority: Priority
    }

    private var storage: [Element] = []
    private var positions: [Int32] = []

    init() {}

    init(minimumCapacity n: Int) {
        positions = [Int32](repeating: -1, count: n)
    }

    private func position(of id: Int) -> Int? {
        guard id >= 0, id < positions.count, positions[id] >= 0 else { return nil }
        return Int(positions[id])
    }

    private mutating func place(_ id: Int, at position: Int) {
        if id >= positions.count {
            positions.append(contentsOf: repeatElement(-1, count: id + 1 - positions.count))
        }
        positions[id] = Int32(position)
    }

    var isEmpty: Bool { storage.isEmpty }
    var count: Int { storage.count }

    func contains(_ id: Int) -> Bool { position(of: id) != nil }

    func priority(of id: Int) -> Priority? {
        guard let pos = position(of: id) else { return nil }
        return storage[pos].priority
    }

    mutating func insert(_ id: Int, priority: Priority) {
        precondition(position(of: id) == nil, "BinaryHeap.insert: id \(id) already present")
        storage.append(Element(id: id, priority: priority))
        let inserted = storage.count - 1
        place(id, at: inserted)
        siftUp(from: inserted)
    }

    @discardableResult
    mutating func push(_ id: Int, priority: Priority) -> Bool {
        if let pos = position(of: id) {
            guard priority < storage[pos].priority else { return false }
            storage[pos].priority = priority
            siftUp(from: pos)
            return true
        }
        insert(id, priority: priority)
        return true
    }

    mutating func decreaseKey(_ id: Int, to priority: Priority) {
        guard let pos = position(of: id) else {
            preconditionFailure("BinaryHeap.decreaseKey: id \(id) not present")
        }
        precondition(priority <= storage[pos].priority, "BinaryHeap.decreaseKey: priority increased")
        storage[pos].priority = priority
        siftUp(from: pos)
    }

    func peek() -> (id: Int, priority: Priority)? {
        guard let first = storage.first else { return nil }
        return (first.id, first.priority)
    }

    mutating func popMin() -> (id: Int, priority: Priority)? {
        guard !storage.isEmpty else { return nil }
        let minElement = storage[0]
        positions[minElement.id] = -1

        let last = storage.removeLast()
        if !storage.isEmpty {
            storage[0] = last
            positions[last.id] = 0
            siftDown(from: 0)
        }
        return (minElement.id, minElement.priority)
    }

    private mutating func siftUp(from index: Int) {
        var child = index
        let element = storage[child]
        while child > 0 {
            let parent = (child - 1) / 2
            guard element.priority < storage[parent].priority else { break }
            storage[child] = storage[parent]
            positions[storage[child].id] = Int32(child)
            child = parent
        }
        storage[child] = element
        positions[element.id] = Int32(child)
    }

    private mutating func siftDown(from index: Int) {
        var parent = index
        let element = storage[parent]
        let n = storage.count
        while true {
            let left = parent * 2 + 1
            let right = left + 1
            var smallest = parent
            var smallestPriority = element.priority

            if left < n, storage[left].priority < smallestPriority {
                smallest = left
                smallestPriority = storage[left].priority
            }
            if right < n, storage[right].priority < smallestPriority {
                smallest = right
            }
            guard smallest != parent else { break }

            storage[parent] = storage[smallest]
            positions[storage[parent].id] = Int32(parent)
            parent = smallest
        }
        storage[parent] = element
        positions[element.id] = Int32(parent)
    }
}
