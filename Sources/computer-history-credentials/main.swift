import Foundation
import Security

// 本可执行文件刻意不依赖活动采集器及其业务逻辑。
// 协议版本未变时，安装器会保留此二进制以延续已授予的钥匙串权限；仅在修复助手协议时递增。
let version = "1"
if CommandLine.arguments.contains("--protocol-version") {
    print(version)
    exit(0)
}
var response: [String: Any] = [:]
do {
    try CredentialStore.configureInteraction(allow: false)
    let bytes = FileHandle.standardInput.readDataToEndOfFile()
    guard let request = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
          let operation = request["operation"] as? String,
          let rootPath = request["root"] as? String else {
        throw NSError(domain: "CredentialRequest", code: 1, userInfo: [NSLocalizedDescriptionKey: "密钥请求格式无效。"])
    }
    let root = URL(fileURLWithPath: rootPath)
    let group = request["groupID"] as? String
    let fallback = request["fallback"] as? Bool ?? false
    // 仅显式恢复动作允许弹出系统认证界面。
    if operation == "authorize" { try CredentialStore.configureInteraction(allow: true) }
    switch operation {
    case "contains": response["exists"] = try CredentialStore.contains(root: root, fallback: fallback, groupID: group)
    case "load", "authorize":
        let key = try CredentialStore.load(root: root, fallback: fallback, groupID: group)
        response["exists"] = key != nil
        if operation == "load" { response["key"] = key }
    case "save":
        guard let key = request["key"] as? String, !key.isEmpty else {
            throw NSError(domain: "CredentialRequest", code: 2, userInfo: [NSLocalizedDescriptionKey: "密钥不能为空。"])
        }
        try CredentialStore.save(key, root: root, fallback: fallback, groupID: group)
    case "remove": try CredentialStore.remove(root: root, fallback: fallback, groupID: group)
    default: throw NSError(domain: "CredentialRequest", code: 3, userInfo: [NSLocalizedDescriptionKey: "未知密钥操作。"])
    }
    response["ok"] = true
} catch {
    response = ["ok": false, "error": String(describing: error)]
}
let output = try JSONSerialization.data(withJSONObject: response, options: [.sortedKeys])
FileHandle.standardOutput.write(output)
exit(response["ok"] as? Bool == true ? 0 : 1)
