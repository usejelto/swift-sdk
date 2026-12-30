// The conformance clock exposes pinning and advancement through SPI.
// Timer scheduling and idle acknowledgement belong to Engine.

import Darwin
// `NSLock` needs Foundation; that is acceptable in this file only, not in Instant.swift.
import Foundation

@_spi(Conformance) public final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var pinned = false
    private var pinnedNow = Instant(0)

    /// The real wall clock. Not pinned.
    @_spi(Conformance) public init() {}

    @_spi(Conformance) public var isPinned: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pinned
    }

    /// When pinned, returns the pinned instant. When not pinned, reads the real clock without
    /// going through `Double`: `clock_gettime(CLOCK_REALTIME, ...)` into `Instant(_:)`.
    @_spi(Conformance) public func now() -> Instant {
        lock.lock()
        defer { lock.unlock() }
        if pinned {
            return pinnedNow
        }
        var ts = timespec()
        clock_gettime(CLOCK_REALTIME, &ts)
        let ms = Int64(ts.tv_sec) * 1_000 + Int64(ts.tv_nsec) / 1_000_000
        return Instant(ms)
    }

    /// Sets `pinned = true` and the value. Once pinned the clock moves only on `advance`.
    @_spi(Conformance) public func pin(to t: Instant) {
        lock.lock()
        defer { lock.unlock() }
        pinned = true
        pinnedNow = t
    }

    /// On a pinned clock, replaces the value with `value.adding(milliseconds)`. On an unpinned
    /// clock this is a no-op (refhost's `Advance` behaves the same way; the caller is expected to
    /// really sleep instead).
    @_spi(Conformance) public func advance(by milliseconds: Int64) {
        lock.lock()
        defer { lock.unlock() }
        guard pinned else { return }
        pinnedNow = pinnedNow.adding(milliseconds)
    }

    /// The device's UTC offset at `instant`, in milliseconds. Read through the C library because
    /// `TimeZone.current` is cached for the life of the process, while `tzset` picks up both a
    /// changed system time zone and a changed `TZ`. An instant the C library cannot represent
    /// has offset 0, which makes its local day the UTC day.
    func utcOffsetMS(at instant: Instant) -> Int64 {
        guard let ms = Int64(instant.description) else { return 0 }
        var seconds = time_t(ms / 1_000 - (ms % 1_000 < 0 ? 1 : 0))
        var local = tm()
        tzset()
        guard localtime_r(&seconds, &local) != nil else { return 0 }
        return Int64(local.tm_gmtoff) * 1_000
    }

    func heartbeatDays(at instant: Instant) -> HeartbeatDays {
        HeartbeatDays(
            utc: instant.utcDayIndex.description,
            local: instant.adding(utcOffsetMS(at: instant)).utcDayIndex.description)
    }

    /// The first instant after `nowMS` at which the UTC day or the device's local day can change.
    /// A clock change before the next local midnight moves that midnight, so the offset in force
    /// there is read as well and the earlier candidate wins; waking early only re-arms.
    func nextDayChangeMS(after nowMS: Int64) -> Int64 {
        let dayMS: Int64 = 86_400_000
        func midnight(after ms: Int64) -> Int64 {
            (ms / dayMS - (ms % dayMS < 0 ? 1 : 0) + 1) * dayMS
        }
        let offset = utcOffsetMS(at: Instant(nowMS))
        let localMidnight = midnight(after: nowMS + offset)
        let atCurrentOffset = localMidnight - offset
        let atOffsetInForce = localMidnight - utcOffsetMS(at: Instant(atCurrentOffset))
        var next = min(midnight(after: nowMS), atCurrentOffset)
        if atOffsetInForce > nowMS { next = min(next, atOffsetInForce) }
        return next
    }
}

/// One instant's UTC day index and the device's local calendar day index, as persisted.
struct HeartbeatDays: Equatable, Sendable {
    let utc: String
    let local: String
}
