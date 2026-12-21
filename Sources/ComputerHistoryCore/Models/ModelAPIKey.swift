import Foundation

/// 通过独立签名的密钥助手（`computer-history-credentials`）读写系统钥匙串中的模型凭据。
public enum ModelAPIKey {
    public static var helperURL: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0])
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .deletingLastPathComponent()
            .appendingPathComponent("computer-history-credentials")
    }

    public static func contains(root: URL, fallback: Bool = false, groupID: String? = nil) throws -> Bool {
        try request("contains", root: root, fallback: fallback, groupID: groupID)["exists"] as? Bool ?? false
    }

    public static func load(root: URL, fallback: Bool = false, groupID: String? = nil) throws -> String? {
        try request("load", root: root, fallback: fallback, groupID: groupID)["key"] as? String
    }

    public static func save(_ key: String, root: URL, fallback: Bool = false, groupID: String? = nil) throws {
        _ = try request("save", root: root, fallback: fallback, groupID: groupID, key: key)
    }

    public static func remove(root: URL, fallback: Bool = false, groupID: String? = nil) throws {
        _ = try request("remove", root: root, fallback: fallback, groupID: groupID)
    }

    public static func authorize(root: URL, fallback: Bool = false, groupID: String? = nil) throws {
        guard try request("authorize", root: root, fallback: fallback, groupID: groupID)["exists"] as? Bool == true else {
            throw ConfigurationInputError.invalid("当前模型端点没有保存密钥。")
        }
        // 单次“允许”仅对当次助手进程有效，此处通过全新后台读取进程验证持久授权已生效。
        guard try load(root: root, fallback: fallback, groupID: groupID) != nil else {
            throw ConfigurationInputError.invalid("密钥访问尚未恢复，请重试并在系统验证中选择“始终允许”。")
        }
    }

    private static func request(
        _ operation: String,
        root: URL,
        fallback: Bool,
        groupID: String?,
        key: String? = nil
    ) throws -> [String: Any] {
        let executable = helperURL
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw ConfigurationInputError.invalid("密钥助手缺失，请重新安装 ComputerHistory。")
        }
        var payload: [String: Any] = [
            "operation": operation,
            "root": root.standardizedFileURL.path,
            "fallback": fallback,
        ]
        payload["groupID"] = groupID
        payload["key"] = key

        let process = Process()
        process.executableURL = executable
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors

        return try SupervisedLifetime.withHelper(process) {
            defer { try? input.fileHandleForWriting.close() }
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: payload))
            try input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  process.terminationStatus == 0,
                  result["ok"] as? Bool == true else {
                let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let message = parsed?["error"] as? String ?? "密钥助手未完成操作，请在设置中恢复密钥访问。"
                throw ConfigurationInputError.invalid(message)
            }
            return result
        }
    }
}
