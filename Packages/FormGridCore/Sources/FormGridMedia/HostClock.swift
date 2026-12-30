import CoreMedia

public enum HostClock {
    /// Current host time. The hub and capture timestamps use this same clock.
    public static var nowNs: Int64 { CMClockGetTime(CMClockGetHostTimeClock()).ns }
}

extension CMTime {
    init(ns: Int64) { self.init(value: ns, timescale: 1_000_000_000) }
    public var ns: Int64 { CMTimeConvertScale(self, timescale: 1_000_000_000, method: .default).value }
}
