import Foundation

extension TurnModel {
    struct Interval {
        var start: Double
        var end: Double
    }

    static func mergeIntervals(_ intervals: [Interval]) -> [Interval] {
        var result: [Interval] = []
        for interval in intervals.sorted(by: { $0.start < $1.start }) {
            if let previous = result.last, interval.start <= previous.end {
                result[result.count - 1].end = max(previous.end, interval.end)
            } else {
                result.append(interval)
            }
        }
        return result
    }

    static func audibleBounds(_ block: Block) -> Interval? {
        let spans = block.spans
        guard let first = spans.first, let last = spans.last,
              first.start.isFinite, last.end.isFinite, last.end > first.start else { return nil }
        return Interval(start: first.start, end: last.end)
    }

    static func duration(_ spans: [Interval]) -> Double { spans.reduce(0) { $0 + $1.end - $1.start } }

    static func intersectionDuration(_ left: [Interval], _ right: [Interval]) -> Double {
        guard let firstLeft = left.first, let lastLeft = left.last,
              let firstRight = right.first, let lastRight = right.last,
              lastLeft.end > firstRight.start, lastRight.end > firstLeft.start else { return 0 }
        var leftIndex = 0
        var rightIndex = 0
        var result: Double = 0
        while leftIndex < left.count && rightIndex < right.count {
            let a = left[leftIndex]
            let b = right[rightIndex]
            result += max(0, min(a.end, b.end) - max(a.start, b.start))
            if a.end <= b.end { leftIndex += 1 } else { rightIndex += 1 }
        }
        return result
    }

    struct Run {
        var speaker: String?
        var blocks: [Block]
        var startMs: Double
        var endMs: Double
        var attested: Bool
        var lastPosition: Int

        /// Frozen once all blocks of the run have been collected.
        var spans: [Interval] = []
        var collisionKey = ""
        var key: String { speaker ?? "Unknown speaker" }
    }

    static func turnRuns(_ blocks: [Block]) -> [Run] {
        var runs: [Run] = []
        var open: [String: Int] = [:]
        for (position, block) in blocks.enumerated() {
            let key = block.speaker ?? "Unknown speaker"
            let bounds = audibleBounds(block)
            if let runIndex = open[key], let bounds, runs[runIndex].attested,
               abs(bounds.start - runs[runIndex].endMs) <= 400,
               seamHasContinuity(runs[runIndex], next: block, position: position, ordered: blocks) {
                runs[runIndex].blocks.append(block)
                runs[runIndex].endMs = max(runs[runIndex].endMs, bounds.end)
                runs[runIndex].lastPosition = position
            } else {
                open[key] = runs.count
                runs.append(Run(speaker: block.speaker, blocks: [block], startMs: bounds?.start ?? block.startMs,
                                endMs: bounds?.end ?? block.endMs, attested: bounds != nil, lastPosition: position))
            }
        }
        for index in runs.indices {
            runs[index].spans = mergeIntervals(runs[index].blocks.flatMap(\.spans))
            let id = String(runs[index].blocks[0].id)
            runs[index].collisionKey = "r_seg_" + String(repeating: "0", count: max(0, 6 - id.count)) + id
        }
        return runs
    }

    static func nearlyTouch(_ left: [Interval], _ right: [Interval]) -> Bool {
        left.contains { a in right.contains { b in max(a.start, b.start) - min(a.end, b.end) <= 20 } }
    }

    static func seamHasContinuity(_ run: Run, next: Block, position: Int, ordered: [Block]) -> Bool {
        if position == run.lastPosition + 1 { return true }
        guard let previous = run.blocks.last else { return false }
        var sawInterveningSpeech = false
        for index in (run.lastPosition + 1)..<position {
            let between = ordered[index]
            if (between.speaker ?? "Unknown speaker") == run.key { continue }
            let spans = between.spans
            if spans.isEmpty { continue }
            sawInterveningSpeech = true
            if nearlyTouch(spans, previous.spans) || nearlyTouch(spans, next.spans) { return true }
        }
        return !sawInterveningSpeech
    }

    struct Seam {
        var beforeID: Int
        var beforeEnd: Double
        var afterStart: Double
    }

    static func seamAround(_ host: Run, start: Double) -> Seam? {
        var beforeIndex: Int?
        for (index, block) in host.blocks.enumerated() {
            if let bounds = audibleBounds(block), bounds.start < start { beforeIndex = index }
        }
        guard let beforeIndex, beforeIndex + 1 < host.blocks.count,
              let before = audibleBounds(host.blocks[beforeIndex]),
              let after = audibleBounds(host.blocks[beforeIndex + 1]) else { return nil }
        return Seam(beforeID: host.blocks[beforeIndex].id, beforeEnd: before.end, afterStart: after.start)
    }

    struct Nest {
        var host: Int
        var beforeID: Int
    }

    private static let maxEnclosedHostFragments = 1
    private static let maxHostStartsInside = 2

    /// Allow a brief multi-word acknowledgement to span at most one enclosed host fragment plus
    /// the resuming host tail, while rejecting a speaker who weaves through the host across
    /// multiple restarts.
    private static func fitsHostFragments(_ host: Run, run: Run) -> Bool {
        var startingInside = 0
        var enclosedInside = 0
        for block in host.blocks {
            guard let bounds = audibleBounds(block) else { continue }
            if bounds.start > run.startMs && bounds.start <= run.endMs {
                startingInside += 1
                if bounds.end <= run.endMs { enclosedInside += 1 }
            }
        }
        return enclosedInside <= maxEnclosedHostFragments && startingInside <= maxHostStartsInside
    }

    static func nestedRuns(_ runs: [Run]) -> [Int: Nest] {
        var candidates: [Int: Nest] = [:]
        for (runIndex, run) in runs.enumerated() {
            guard run.attested, duration(run.spans) <= 2000 else { continue }
            var best: Nest?
            var bestBeforeEnd = -Double.infinity
            var bestSpan: Double = -1
            for (hostIndex, host) in runs.enumerated() {
                guard hostIndex != runIndex, host.attested, host.key != run.key,
                      host.blocks.count >= 2, let first = host.spans.first, let last = host.spans.last,
                      first.start < run.startMs, last.end >= run.endMs, run.endMs <= host.endMs,
                      let seam = seamAround(host, start: run.startMs) else { continue }
                guard fitsHostFragments(host, run: run), run.startMs - seam.beforeEnd <= 500,
                      seam.afterStart - run.endMs <= 500 else { continue }
                let span = host.endMs - host.startMs
                if seam.beforeEnd > bestBeforeEnd || (seam.beforeEnd == bestBeforeEnd && span > bestSpan) {
                    best = Nest(host: hostIndex, beforeID: seam.beforeID)
                    bestBeforeEnd = seam.beforeEnd
                    bestSpan = span
                }
            }
            if let best { candidates[runIndex] = best }
        }
        // A candidate host cannot itself be nested: exactly one level of chips.
        return candidates.filter { candidates[$0.value.host] == nil }
    }

    struct Collision {
        var left: Int
        var right: Int
        var duration: Double
    }

    static func competingSpeakers(_ runs: [Run], nested: [Int: Nest]) -> [Int: [String]] {
        var collisions: [Collision] = []
        let spans = runs.map(\.spans)
        for left in runs.indices {
            for right in (left + 1)..<runs.count where runs[left].key != runs[right].key {
                // Nested speech is already represented by a chip, so it cannot add a competing label.
                if nested[right]?.host == left || nested[left]?.host == right { continue }
                let overlap = intersectionDuration(spans[left], spans[right])
                if overlap >= 150 {
                    collisions.append(Collision(left: left, right: right, duration: overlap))
                }
            }
        }
        // Viewer stable sort: largest collision, then the zero-padded string block key.
        // Lexical and numeric ordering differ once indices grow beyond six digits.
        collisions = collisions.enumerated().sorted { a, b in
            if a.element.duration != b.element.duration { return a.element.duration > b.element.duration }
            let aID = runs[a.element.left].collisionKey
            let bID = runs[b.element.left].collisionKey
            return aID == bID ? a.offset < b.offset : aID < bID
        }.map(\.element)
        var result: [Int: [String]] = [:]
        for collision in collisions {
            let pairs = [(collision.left, runs[collision.right].key), (collision.right, runs[collision.left].key)]
            for (index, speaker) in pairs where !(result[index] ?? []).contains(speaker) {
                result[index, default: []].append(speaker)
            }
        }
        return result
    }
}
