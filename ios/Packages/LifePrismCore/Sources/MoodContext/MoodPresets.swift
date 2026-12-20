import Foundation

/// Deterministic mood lexicon presets matching `contracts/fixtures/presets_v1.json` byte-for-byte.
public enum MoodPresets {
    public struct WordSpec: Sendable {
        public let id: String
        public let name: String
        public let icon: String
        public let color: String
        public let suggestedScore: Int64
        public let sortOrder: Int64
    }

    public struct FactorSpec: Sendable {
        public let id: String
        public let name: String
        public let sortOrder: Int64
    }

    public static let words: [WordSpec] = [
        WordSpec(id: "preset-word-joy", name: "喜悦", icon: "Sun", color: "#fed7aa", suggestedScore: 90, sortOrder: 0),
        WordSpec(id: "preset-word-calm", name: "宁静", icon: "Wind", color: "#d1fae5", suggestedScore: 70, sortOrder: 1),
        WordSpec(id: "preset-word-pensive", name: "沉思", icon: "Cloud", color: "#cbd5e1", suggestedScore: 50, sortOrder: 2),
        WordSpec(id: "preset-word-anger", name: "愤怒", icon: "Flame", color: "#fb7185", suggestedScore: 40, sortOrder: 3),
        WordSpec(id: "preset-word-guilt", name: "内疚", icon: "ShieldAlert", color: "#8589c9", suggestedScore: 35, sortOrder: 4),
        WordSpec(id: "preset-word-melancholy", name: "忧郁", icon: "Moon", color: "#a5b4fc", suggestedScore: 30, sortOrder: 5),
        WordSpec(id: "preset-word-sorrow", name: "悲伤", icon: "Heart", color: "#52525b", suggestedScore: 10, sortOrder: 6),
    ]

    public static let factors: [FactorSpec] = [
        FactorSpec(id: "preset-factor-health", name: "健康", sortOrder: 0),
        FactorSpec(id: "preset-factor-fitness", name: "健身", sortOrder: 1),
        FactorSpec(id: "preset-factor-self-care", name: "自我照顾", sortOrder: 2),
        FactorSpec(id: "preset-factor-hobby", name: "爱好", sortOrder: 3),
        FactorSpec(id: "preset-factor-identity", name: "身份", sortOrder: 4),
        FactorSpec(id: "preset-factor-mind", name: "心灵", sortOrder: 5),
        FactorSpec(id: "preset-factor-community", name: "社群", sortOrder: 6),
        FactorSpec(id: "preset-factor-family", name: "家人", sortOrder: 7),
        FactorSpec(id: "preset-factor-friends", name: "朋友", sortOrder: 8),
        FactorSpec(id: "preset-factor-intimacy", name: "亲密关系", sortOrder: 9),
        FactorSpec(id: "preset-factor-dating", name: "约会", sortOrder: 10),
        FactorSpec(id: "preset-factor-chores", name: "家务", sortOrder: 11),
        FactorSpec(id: "preset-factor-work", name: "工作", sortOrder: 12),
        FactorSpec(id: "preset-factor-education", name: "教育", sortOrder: 13),
        FactorSpec(id: "preset-factor-travel", name: "旅行", sortOrder: 14),
        FactorSpec(id: "preset-factor-weather", name: "天气", sortOrder: 15),
        FactorSpec(id: "preset-factor-news", name: "时事", sortOrder: 16),
        FactorSpec(id: "preset-factor-money", name: "金钱", sortOrder: 17),
    ]
}
