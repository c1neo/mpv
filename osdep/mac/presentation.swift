/*
 * This file is part of mpv.
 *
 * mpv is free software) you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation) either
 * version 2.1 of the License, or (at your option) any later version.
 *
 * mpv is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY) without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with mpv.  If not, see <http://www.gnu.org/licenses/>.
 */

import Foundation

extension Presentation {
    struct Time {
        let cvTime: CVTimeStamp
        var skipped: Int64 = 0
        var time: Int64 { return mp_time_ns_from_raw_time(mp_raw_time_ns_from_mach(cvTime.hostTime)) }
        var duration: Int64 {
            let durationSeconds = Double(cvTime.videoRefreshPeriod) / Double(cvTime.videoTimeScale)
            return Int64(durationSeconds * Presentation.nanoPerSecond * cvTime.rateScalar)
        }

        init(_ time: CVTimeStamp) {
            cvTime = time
        }
    }
}

class Presentation {
    unowned var common: Common
    // add() runs on the CVDisplayLink thread and next() on the VO thread.
    // The lock only guards `times` and `expired`; no callbacks or backend
    // locks are taken.
    let lock = NSLock()
    var times: [Time] = []
    // Expired entries pruned in add() since the last next() call. next()
    // would otherwise have removed them itself, so include them in the
    // skipped-vsync count to preserve its exact semantics.
    var expired: Int64 = 0
    // Bound memory if timestamps are far in the future or add() is called
    // much faster than the clock advances, even without next() calls.
    static let maxTimes = 256
    static let nanoPerSecond: Double = 1e+9

    init(common com: Common) {
        common = com
    }

    func add(time: CVTimeStamp) {
        lock.lock()
        defer { lock.unlock() }
        // Sample the time under the lock so an add() pruning never uses a
        // later cutoff than a next() serialized after it.
        let now = mp_time_ns()
        let count = times.count
        times.removeAll(where: { $0.time <= now })
        expired += Int64(count - times.count)
        // Cap the buffer even if timestamps stay in the future; count
        // dropped entries as expired so skipped-vsync accounting stays sane.
        if times.count >= Self.maxTimes {
            let drop = times.count - Self.maxTimes + 1
            times.removeFirst(drop)
            expired += Int64(drop)
        }
        times.append(Time(time))
    }

    func next() -> Time? {
        lock.lock()
        defer { lock.unlock() }
        let now = mp_time_ns()
        let count = times.count
        times.removeAll(where: { $0.time <= now })
        let removed = Int64(count - times.count)
        let totalExpired = expired + removed
        expired = 0
        var time = times.first
        time?.skipped = max(totalExpired - 1, 0)

        return time
    }
}
