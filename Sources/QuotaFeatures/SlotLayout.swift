import QuotaCore

public enum SlotLayout {
    public static let capacity = 4
    public static let perSide = capacity / 2

    public static func placement<T>(_ visible: [T], left: Bool) -> [T] {
        Array(visible.dropFirst(left ? 0 : perSide).prefix(perSide))
    }

    public static func monitoredIDs(_ slots: [Slot]) -> Set<Int> {
        Set(slots.compactMap { $0.connection?.isVisible == true ? $0.index : nil })
    }
}
