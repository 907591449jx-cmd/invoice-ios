// 卡密互通自检入口（仅 CI 用）。
// Swift 要求带顶层语句的文件必须命名为 main.swift，所以单独放一个目录。
import Foundation
exit(Int32(LicenseSelfTest.run()))
