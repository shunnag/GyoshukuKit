private import Darwin
import Foundation

/// 呼出側の thread の QoS。GCD へ渡す仕事と自前の Thread を同じ優先度で動かす。
struct CallerQoS {
    let dispatch: DispatchQoS
    let thread: QualityOfService

    /// 仕事を渡すたびに読む。同じ writer が別の QoS の thread から呼ばれることがある。
    static var current: Self {
        switch qos_class_self() {
        case QOS_CLASS_USER_INTERACTIVE: Self(dispatch: .userInteractive, thread: .userInteractive)
        case QOS_CLASS_USER_INITIATED: Self(dispatch: .userInitiated, thread: .userInitiated)
        case QOS_CLASS_UTILITY: Self(dispatch: .utility, thread: .utility)
        case QOS_CLASS_BACKGROUND: Self(dispatch: .background, thread: .background)
        default: Self(dispatch: .default, thread: .default)
        }
    }
}
