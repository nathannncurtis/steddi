import Foundation

/// Banned edge sequences. A two-edge sequence is a plain banned turn; a longer one
/// is banned only when its edges are driven in that order.
struct TurnRestrictions: Sendable, Equatable {
    struct State: Sendable, Equatable {
        let edge: EdgeIndex
        var banned: Set<EdgeIndex> = []
        var next: [EdgeIndex: Int32] = [:]
    }

    static let noState: Int32 = -1

    let sequences: [[EdgeIndex]]
    private(set) var states: [State] = []
    private var roots: [EdgeIndex: Int32] = [:]

    init(sequences: [[EdgeIndex]] = []) {
        self.sequences = sequences.filter { $0.count >= 2 }
        for sequence in self.sequences {
            var current: Int32
            if let root = roots[sequence[0]] {
                current = root
            } else {
                current = append(sequence[0])
                roots[sequence[0]] = current
            }
            for edge in sequence.dropFirst().dropLast() {
                if let existing = states[Int(current)].next[edge] {
                    current = existing
                } else {
                    let added = append(edge)
                    states[Int(current)].next[edge] = added
                    current = added
                }
            }
            states[Int(current)].banned.insert(sequence[sequence.count - 1])
        }
    }

    private mutating func append(_ edge: EdgeIndex) -> Int32 {
        states.append(State(edge: edge))
        return Int32(states.count - 1)
    }

    var isEmpty: Bool { sequences.isEmpty }

    func rootState(for edge: EdgeIndex) -> Int32 {
        roots[edge] ?? Self.noState
    }

    /// The state after driving from `edge` onto `out`, or nil when that move is banned.
    func advance(_ state: Int32, from edge: EdgeIndex, to out: EdgeIndex) -> Int32? {
        var following = Self.noState
        if state >= 0 {
            if states[Int(state)].banned.contains(out) { return nil }
            following = states[Int(state)].next[out] ?? Self.noState
        }
        let root = rootState(for: edge)
        if root >= 0, root != state {
            if states[Int(root)].banned.contains(out) { return nil }
            if following < 0 { following = states[Int(root)].next[out] ?? Self.noState }
        }
        return following
    }
}
