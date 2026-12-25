// 负载次数：快测用最小够证明的次数；夜跑（Tests/Kernel/nightly.sh 设 KERNEL_TEST_LOAD=nightly）用大次数。
// 两边断言一样，只是次数不同。
import Foundation

enum Load {
    static let nightly = ProcessInfo.processInfo.environment["KERNEL_TEST_LOAD"] == "nightly"

    static func pick(quick: Int, nightly big: Int) -> Int { nightly ? big : quick }
}
