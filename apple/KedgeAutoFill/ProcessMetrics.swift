// SPDX-License-Identifier: GPL-2.0-or-later
import Darwin

/// The extension's own resource use, for the M2 measurements: time since
/// the process started, and its physical footprint, which is what the
/// system's memory limit for extensions counts.
enum ProcessMetrics {
    struct Sample: Sendable {
        let sinceStart: Duration
        let footprint: UInt64
        let peakFootprint: UInt64
    }

    static func sample() -> Sample? {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        guard status == 0 else { return nil }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let ticks = mach_absolute_time() &- usage.ri_proc_start_abstime
        let nanoseconds = ticks * UInt64(timebase.numer) / UInt64(timebase.denom)
        return Sample(sinceStart: .nanoseconds(Int64(nanoseconds)),
                      footprint: usage.ri_phys_footprint,
                      peakFootprint: usage.ri_lifetime_max_phys_footprint)
    }
}

extension Duration {
    var milliseconds: Double {
        Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
    }
}
