import Foundation

/// Deterministic ACT Personal Values Field presets matching `contracts/fixtures/presets_v1.json` byte-for-byte.
public enum ValuesPresets {
    public struct ScenarioSpec: Sendable {
        public let id: String
        public let kind: ScenarioKind
        public let context: String
        public let commitment: String
        public let practice: String
        public let quadrant: Int64
    }

    public struct CoreValueSpec: Sendable {
        public let id: String
        public let roman: String
        public let keyword: String
        public let english: String
        public let essence: String
        public let accent: String
        public let haloRgb: String
        public let worldX: Double
        public let worldY: Double
        public let worldZ: Double
        public let mobileX: Double
        public let mobileY: Double
        public let scenarios: [ScenarioSpec]
    }

    public struct FilamentSpec: Sendable {
        public let id: String
        public let fromValueId: String
        public let toValueId: String
        public let tension: Double
    }

    public static let coreValues: [CoreValueSpec] = [
        CoreValueSpec(
            id: "val-freedom",
            roman: "I",
            keyword: "自由",
            english: "Autonomy",
            essence: "不为讨好而出让主权，在清醒的边界里自主选择。",
            accent: "#2B4C6F",
            haloRgb: "43, 76, 111",
            worldX: -0.66,
            worldY: -0.56,
            worldZ: 1.05,
            mobileX: -0.46,
            mobileY: -0.58,
            scenarios: [
                ScenarioSpec(
                    id: "sc-freedom-1",
                    kind: .situation,
                    context: "当短期收益与长期自主冲突时",
                    commitment: "宁可慢一步，也不签下出卖时间主导权的契约。",
                    practice: "先问三年后的自己是否仍愿身处其中；若答案含糊，便温和而坚定地回绝。",
                    quadrant: 0
                ),
                ScenarioSpec(
                    id: "sc-freedom-2",
                    kind: .situation,
                    context: "当群体情绪裹挟判断时",
                    commitment: "退后半步，保留独立观察与暂时沉默的权利。",
                    practice: "不因害怕落单而急于表态，让事实沉淀过夜，再发出真正属于自己的声音。",
                    quadrant: 1
                ),
                ScenarioSpec(
                    id: "sc-freedom-3",
                    kind: .role,
                    context: "作为伴侣与家人",
                    commitment: "做彼此的归处，而非试图修剪对方枝叶的园丁。",
                    practice: "尊重对方独处的留白与不同步的节奏，用信任替代盘问与掌控。",
                    quadrant: 2
                ),
                ScenarioSpec(
                    id: "sc-freedom-4",
                    kind: .role,
                    context: "作为自身时间的掌舵者",
                    commitment: "每周留出不被日程切碎的整块空白，用来发呆、阅读与漫步。",
                    practice: "把留白当作不可挪用的要事，而非忙完一切之后才配享有的剩余。",
                    quadrant: 3
                ),
            ]
        ),
        CoreValueSpec(
            id: "val-health",
            roman: "II",
            keyword: "健康",
            english: "Vitality",
            essence: "把身体当作此生唯一的居所，而非透支换取成绩的耗材。",
            accent: "#2D5A47",
            haloRgb: "45, 90, 71",
            worldX: 0.04,
            worldY: -0.74,
            worldZ: 0.94,
            mobileX: 0.46,
            mobileY: -0.44,
            scenarios: [
                ScenarioSpec(
                    id: "sc-health-1",
                    kind: .situation,
                    context: "当截止日期逼近、焦虑催促熬夜时",
                    commitment: "在精疲力竭前主动停笔，把睡眠置于效率之上。",
                    practice: "深知疲惫时的仓促产出常需加倍返工，清醒的八小时远胜混沌的深夜。",
                    quadrant: 0
                ),
                ScenarioSpec(
                    id: "sc-health-2",
                    kind: .situation,
                    context: "当情绪持续紧绷或陷入内耗时",
                    commitment: "先让身体动起来，用步行、流汗与深呼吸松开死结。",
                    practice: "不在久坐与屏幕前试图想通一切，去见风、见树，让神经系统先回到地面。",
                    quadrant: 1
                ),
                ScenarioSpec(
                    id: "sc-health-3",
                    kind: .role,
                    context: "作为自己身体的长期守护人",
                    commitment: "规律进食、坚持力量与耐力训练，像照料老友一样倾听疲惫信号。",
                    practice: "不追求极端自律的表演，只维护能持续十年的温和节律。",
                    quadrant: 2
                ),
                ScenarioSpec(
                    id: "sc-health-4",
                    kind: .role,
                    context: "作为身边人的同行者",
                    commitment: "不把消耗当敬业，在共事与相处中传递松弛而可持续的节奏。",
                    practice: "提醒彼此按时吃饭与休息，让同行之路走得更远而非更快燃尽。",
                    quadrant: 3
                ),
            ]
        ),
        CoreValueSpec(
            id: "val-honesty",
            roman: "III",
            keyword: "诚实",
            english: "Candor",
            essence: "对世界保持准确，对自己不编织体面的借口。",
            accent: "#8F3D26",
            haloRgb: "143, 61, 38",
            worldX: 0.72,
            worldY: -0.34,
            worldZ: 1.08,
            mobileX: -0.48,
            mobileY: -0.02,
            scenarios: [
                ScenarioSpec(
                    id: "sc-honesty-1",
                    kind: .situation,
                    context: "当犯错或判断失误已经发生时",
                    commitment: "第一时间直面事实，不粉饰、不甩锅，把力气用在修补上。",
                    practice: "承认「这里我没做好」比编造十个理由更省力，也更值得托付。",
                    quadrant: 0
                ),
                ScenarioSpec(
                    id: "sc-honesty-2",
                    kind: .situation,
                    context: "当内心并不认可却碍于情面时",
                    commitment: "带着善意说出真实想法，不以敷衍换取表面和平。",
                    practice: "把「对事的坦诚」与「对人的温和」放在同一句话里，不做沉默的埋怨者。",
                    quadrant: 1
                ),
                ScenarioSpec(
                    id: "sc-honesty-3",
                    kind: .role,
                    context: "作为自我觉察的记录者",
                    commitment: "直视自己的嫉妒、怯懦与虚荣，不把逃避包装成豁达。",
                    practice: "定期写下未加修饰的真实感受，唯有看见真相，改变才会真正发生。",
                    quadrant: 2
                ),
                ScenarioSpec(
                    id: "sc-honesty-4",
                    kind: .role,
                    context: "作为协作者与承诺者",
                    commitment: "做不到的事提前言明，一旦应承便交付不打折的确定性。",
                    practice: "宁可在起点显得谨慎，也不在终点留下含糊的交代。",
                    quadrant: 3
                ),
            ]
        ),
        CoreValueSpec(
            id: "val-creation",
            roman: "IV",
            keyword: "创造",
            english: "Craft",
            essence: "不止步于消费与评判，亲手把微小的念头雕琢成形。",
            accent: "#85581F",
            haloRgb: "133, 88, 31",
            worldX: -0.7,
            worldY: 0.44,
            worldZ: 0.96,
            mobileX: 0.48,
            mobileY: 0.12,
            scenarios: [
                ScenarioSpec(
                    id: "sc-creation-1",
                    kind: .situation,
                    context: "当面对粗糙的现状或无解的抱怨时",
                    commitment: "少做一句旁观的叹息，先动手做出第一个可用的雏形。",
                    practice: "允许最初的版本笨拙，但绝不让它停留在脑海的完美空想里。",
                    quadrant: 0
                ),
                ScenarioSpec(
                    id: "sc-creation-2",
                    kind: .situation,
                    context: "当灵感枯竭、重复消耗热情时",
                    commitment: "跨出熟悉领域去观察、拆解与提问，让好奇心重新点火。",
                    practice: "去读一本毫不相干的书，走一条陌生的街，在日常褶皱里采集新的原料。",
                    quadrant: 1
                ),
                ScenarioSpec(
                    id: "sc-creation-3",
                    kind: .role,
                    context: "作为手艺人与建造者",
                    commitment: "在别人看不见的细节处依然讲究，对经手的作品抱有敬意。",
                    practice: "不为迎合短暂流量而降低质地，愿十年后回看仍觉坦然。",
                    quadrant: 2
                ),
                ScenarioSpec(
                    id: "sc-creation-4",
                    kind: .role,
                    context: "作为终身学徒",
                    commitment: "永远保持初学者的谦逊，把每一次卡壳都当作手艺长进的入口。",
                    practice: "敢于向更年轻或不同领域的人请教，不让过往经验硬化成偏见。",
                    quadrant: 3
                ),
            ]
        ),
        CoreValueSpec(
            id: "val-restraint",
            roman: "V",
            keyword: "克制",
            english: "Stillness",
            essence: "知道什么不必拥有、不必争辩、不必立刻反应。",
            accent: "#3D4249",
            haloRgb: "61, 66, 73",
            worldX: 0.02,
            worldY: 0.66,
            worldZ: 1.02,
            mobileX: -0.45,
            mobileY: 0.56,
            scenarios: [
                ScenarioSpec(
                    id: "sc-restraint-1",
                    kind: .situation,
                    context: "当怒意或委屈涌上喉头时",
                    commitment: "停顿十秒再开口，不让瞬间的锋利刺伤长久的关系。",
                    practice: "先分辨此刻是想解决问题，还是只想发泄情绪；若是后者，先闭嘴喝口水。",
                    quadrant: 0
                ),
                ScenarioSpec(
                    id: "sc-restraint-2",
                    kind: .situation,
                    context: "当信息过载、处处都在制造紧迫感时",
                    commitment: "主动关闭多余的噪音，一次只把一件事做到沉静。",
                    practice: "明白「错过大多数热闹」正是专注的代价，也是内心安稳的前提。",
                    quadrant: 1
                ),
                ScenarioSpec(
                    id: "sc-restraint-3",
                    kind: .role,
                    context: "作为拥有选择权的人",
                    commitment: "在占优势时不咄咄逼人，在得意时保留一分清醒与余地。",
                    practice: "真正的力量是能做却选择不做，把分寸感留给弱处与暗处。",
                    quadrant: 2
                ),
                ScenarioSpec(
                    id: "sc-restraint-4",
                    kind: .role,
                    context: "作为欲望的观察者",
                    commitment: "区分真实所需与被制造的匮乏，过轻盈而有质地的生活。",
                    practice: "任何非必需的购置前搁置七日，留下的才是真正滋养日常的物件。",
                    quadrant: 3
                ),
            ]
        ),
        CoreValueSpec(
            id: "val-connection",
            roman: "VI",
            keyword: "联结",
            english: "Kinship",
            essence: "认真看见具体的人，在孤独的世界里递出真实的温度。",
            accent: "#6B3B52",
            haloRgb: "107, 59, 82",
            worldX: 0.68,
            worldY: 0.42,
            worldZ: 0.92,
            mobileX: 0.45,
            mobileY: 0.68,
            scenarios: [
                ScenarioSpec(
                    id: "sc-connection-1",
                    kind: .situation,
                    context: "当重要的人正在倾诉困境时",
                    commitment: "放下手机与说教冲动，先完整地听见对方的处境。",
                    practice: "很多时候人需要的不是立刻被修好，而是被确认「我听见你了，我在这里」。",
                    quadrant: 0
                ),
                ScenarioSpec(
                    id: "sc-connection-2",
                    kind: .situation,
                    context: "当忙碌让人渐渐疏远老友与亲人时",
                    commitment: "不等「有空」，主动发去一句不带功利的问候或约一顿饭。",
                    practice: "关系不是存进银行的死期，而是需要反复灌溉的活水。",
                    quadrant: 1
                ),
                ScenarioSpec(
                    id: "sc-connection-3",
                    kind: .role,
                    context: "作为朋友与倾听者",
                    commitment: "守口如瓶，在对方低谷时不轻慢，在对方高光时真心欢喜。",
                    practice: "做那个不必端着姿态也能放心拨通电话的人。",
                    quadrant: 2
                ),
                ScenarioSpec(
                    id: "sc-connection-4",
                    kind: .role,
                    context: "作为公共空间里的陌生人",
                    commitment: "对服务者、长者与擦肩而过的人保持礼貌与温和的耐心。",
                    practice: "相信微小的善意会在看不见的地方继续流动，让彼此的一天松快一点。",
                    quadrant: 3
                ),
            ]
        ),
    ]

    public static let filaments: [FilamentSpec] = [
        FilamentSpec(id: "fil-freedom-creation", fromValueId: "val-freedom", toValueId: "val-creation", tension: 0.85),
        FilamentSpec(id: "fil-freedom-health", fromValueId: "val-freedom", toValueId: "val-health", tension: 0.7),
        FilamentSpec(id: "fil-health-honesty", fromValueId: "val-health", toValueId: "val-honesty", tension: 0.55),
        FilamentSpec(id: "fil-honesty-connection", fromValueId: "val-honesty", toValueId: "val-connection", tension: 0.92),
        FilamentSpec(id: "fil-creation-restraint", fromValueId: "val-creation", toValueId: "val-restraint", tension: 0.6),
        FilamentSpec(id: "fil-restraint-connection", fromValueId: "val-restraint", toValueId: "val-connection", tension: 0.75),
        FilamentSpec(id: "fil-freedom-restraint", fromValueId: "val-freedom", toValueId: "val-restraint", tension: 0.9),
        FilamentSpec(id: "fil-health-restraint", fromValueId: "val-health", toValueId: "val-restraint", tension: 0.65),
    ]
}
