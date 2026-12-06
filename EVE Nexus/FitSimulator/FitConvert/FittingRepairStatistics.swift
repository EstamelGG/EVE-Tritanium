enum FittingRepairStatistics {
    static func armorRepairAmount(
        attributes: [String: Double], groupID: Int, chargeQuantity: Int?
    ) -> Double {
        let amount = attributes["armorDamageAmount"] ?? 0
        // 装料倍率只作用于有剩余装料的辅助装甲维修器，不写回原始属性。
        guard groupID == 1199, (chargeQuantity ?? 0) > 0 else { return amount }
        return amount * (attributes["chargedArmorDamageMultiplier"] ?? 1)
    }
}
