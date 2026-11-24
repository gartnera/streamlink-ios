import Foundation

/// OLED burn-in guard: steps the video 1 physical pixel at a time, back and
/// forth between -50 and +50 px, one step every few seconds (a full cycle is
/// 10 minutes), so static parts of a stream don't sit on the same pixels.
enum PixelShift {
    static let settingKey = "tv_oled_shift"
    /// Pixels either side of center.
    static let range = 50
    /// Seconds per 1 px step. A debug default can shorten it for testing.
    static var stepInterval: TimeInterval {
        let override = UserDefaults.standard.double(forKey: "tv_oled_shift_interval")
        return override > 0 ? override : 3
    }

    /// The offset in physical pixels at `date`: a triangle wave over whole
    /// steps, -range … +range … -range.
    static func pixels(at date: Date) -> Int {
        let step = Int(date.timeIntervalSinceReferenceDate / stepInterval)
        let p = step % (4 * range)   // 0 ..< 200
        return p <= 2 * range ? p - range : 3 * range - p
    }
}
