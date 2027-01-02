import AppKit
import Combine
import Foundation
import Network

/// 自检入口：纯函数断言 + 集成断言（含 HTTP 解码、增量读取契约、tick 状态机）。
/// `swift run kimi-companion --self-check` 调用；**不做任何真实网络请求**，也不碰真实 UI。
public enum SelfCheck {
    public static func run() -> Int {
        let support = SelfCheckSupport()
        section01(support)
        section02(support)
        section03(support)
        section04(support)
        section05(support)
        section06(support)
        section07(support)
        section08(support)
        section09(support)
        section10(support)
        section11(support)
        section12(support)
        section13(support)
        section14(support)
        section15(support)
        section16(support)
        section17(support)
        section18(support)
        section19(support)
        section20(support)
        section21(support)
        section22(support)
        section23(support)
        section24(support)
        section25(support)
        section26(support)
        section27(support)
        section28(support)
        section29(support)
        section30(support)
        section31(support)
        section32(support)
        section33(support)
        section34(support)
        section35(support)
        section36(support)
        section37(support)
        section38(support)
        section39(support)
        section40(support)
        section41(support)
        section42(support)
        section43(support)
        section44(support)
        section45(support)
        section46(support)
        section47(support)
        section48(support)
        section49(support)
        section50(support)
        section51(support)
        section52(support)
        section53(support)
        section54(support)
        section55(support)
        section56(support)
        section57(support)
        section58(support)
        section59(support)
        return finish(support.failures)
    }

    /// 统一收尾：0 = 全部通过，1 = 有失败。
    private static func finish(_ failures: [String]) -> Int {
        if failures.isEmpty {
            print("[self-check] OK (全部通过)")
            return 0
        }
        print("[self-check] FAIL (\(failures.count)):")
        for f in failures { print("  - \(f)") }
        return 1
    }
}
