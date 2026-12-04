import Foundation

/// A model behind a command-line tool on this Mac: Claude Code (`claude`) or Codex (`codex`).
/// The tool sends the notes and the transcript to Anthropic or to OpenAI, with the account that the tool uses.
/// Tinta runs the tool without tools of its own, without MCP servers, and in an empty folder,
/// because the transcript can contain instructions.
struct CLIModel: SummaryModel {
    enum Tool: String {
        case claude, codex

        /// The name of the command.
        var command: String { rawValue }
        var displayName: String { self == .claude ? "Claude" : "Codex" }
        var company: String { self == .claude ? "Anthropic" : "OpenAI" }
    }

    let tool: Tool
    /// The model, such as "sonnet" for Claude or a model name for Codex. Empty for the default model of the tool.
    let model: String
    let executable: URL

    // These models have a large context. 300,000 characters are about 85,000 tokens, more than 4 hours of speech.
    let partCharacters = 300_000
    let finalCharacters = 300_000

    /// The longest time that one request can take.
    private static let timeout: TimeInterval = 15 * 60

    /// The name of the model for the summary history, such as "Claude (sonnet)".
    var authorName: String { model.isEmpty ? tool.displayName : "\(tool.displayName) (\(model))" }

    static func load(tool: Tool, model: String) throws -> CLIModel {
        guard let executable = find(tool) else { throw EngineError(notFound(tool)) }
        return CLIModel(tool: tool, model: model.trimmingCharacters(in: .whitespaces), executable: executable)
    }

    static func status(tool: Tool, model: String) -> [String: Any] {
        guard find(tool) != nil else { return ["available": false, "reason": notFound(tool)] }
        let name = CLIModel(tool: tool, model: model, executable: URL(fileURLWithPath: "/")).authorName
        return ["available": true, "model": name]
    }

    private static func notFound(_ tool: Tool) -> String {
        let product = tool == .claude ? "Claude Code" : "Codex"
        return "Tinta cannot find the \(tool.command) command of \(product). Install \(product), sign in, and then try again."
    }

    /// The command in the usual install folders, or in the PATH of the login shell. An app that starts
    /// from Finder has a short PATH, so it does not find the command in the PATH of Terminal.
    static func find(_ tool: Tool) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let folders = [
            "\(home)/.local/bin", "\(home)/.claude/local", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.npm-global/bin",
            "\(home)/.bun/bin", "\(home)/.volta/bin",
        ]
        for folder in folders {
            let path = "\(folder)/\(tool.command)"
            if FileManager.default.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
        }
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        guard let result = try? run(URL(fileURLWithPath: shell), ["-lc", "command -v \(tool.command)"], input: "", timeout: 10),
            result.status == 0
        else { return nil }
        let path = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: path) ? URL(fileURLWithPath: path) : nil
    }

    func notes(instructions: String, prompt: String) async throws -> String {
        switch tool {
        case .claude: return try claude(instructions: instructions, prompt: prompt, schema: false).text
        case .codex: return try codex(prompt: instructions + "\n\n" + prompt, schema: false)
        }
    }

    func summary(instructions: String, prompt: String) async throws -> SummaryParts {
        switch tool {
        case .claude:
            let answer = try claude(instructions: instructions, prompt: prompt + SummaryParts.jsonInstructions, schema: true)
            if let value = answer.structured { return SummaryParts(json: value) }
            return try SummaryParts(jsonText: answer.text)
        case .codex:
            return try SummaryParts(jsonText: codex(prompt: instructions + "\n\n" + prompt + SummaryParts.jsonInstructions, schema: true))
        }
    }

    /// Runs `claude -p`. Its JSON output has the answer in `result`, and the answer of a schema in `structured_output`.
    private func claude(instructions: String, prompt: String, schema: Bool) throws -> (text: String, structured: [String: Any]?) {
        var arguments = [
            "-p", "--output-format", "json", "--tools", "", "--strict-mcp-config", "--setting-sources", "",
            "--disable-slash-commands", "--no-session-persistence", "--system-prompt", instructions,
        ]
        if schema { arguments += ["--json-schema", SummaryParts.jsonSchemaText] }
        if !model.isEmpty { arguments += ["--model", model] }
        let folder = try Self.emptyFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = try Self.run(executable, arguments, input: prompt, timeout: Self.timeout, folder: folder)
        let value = (try? JSONSerialization.jsonObject(with: Data(result.output.utf8))) as? [String: Any]
        let text = value?["result"] as? String ?? ""
        if result.status != 0 || value?["is_error"] as? Bool == true || value == nil {
            let detail = text.isEmpty ? Self.lastLines(result.errors.isEmpty ? result.output : result.errors) : text
            throw EngineError("Claude Code could not write the summary: \(detail)")
        }
        return (text, value?["structured_output"] as? [String: Any])
    }

    /// Runs `codex exec`, which writes its last message to a file.
    private func codex(prompt: String, schema: Bool) throws -> String {
        let folder = try Self.emptyFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        // The answer and the schema go in a separate folder, so the empty working folder stays empty.
        let files = try Self.emptyFolder()
        defer { try? FileManager.default.removeItem(at: files) }
        let answer = files.appendingPathComponent("answer.txt")
        var arguments = [
            "exec", "--ephemeral", "--ignore-user-config", "--ignore-rules", "--skip-git-repo-check", "--sandbox", "read-only",
            "-C", folder.path, "--color", "never", "-o", answer.path,
        ]
        if schema {
            let file = files.appendingPathComponent("schema.json")
            try Data(SummaryParts.jsonSchemaText.utf8).write(to: file)
            arguments += ["--output-schema", file.path]
        }
        if !model.isEmpty { arguments += ["-m", model] }
        arguments.append("-")
        let result = try Self.run(executable, arguments, input: prompt, timeout: Self.timeout, folder: folder)
        guard result.status == 0, let text = try? String(contentsOf: answer, encoding: .utf8), !text.isEmpty else {
            throw EngineError("Codex could not write the summary: \(Self.lastLines(result.errors.isEmpty ? result.output : result.errors))")
        }
        return text
    }

    private static func emptyFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tinta-summary-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func lastLines(_ text: String) -> String {
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return lines.suffix(3).joined(separator: " ").prefix(500).description
    }

    /// Runs a command with `input` on stdin, and returns its exit status, stdout, and stderr.
    /// The command stops after `timeout` seconds.
    static func run(
        _ executable: URL, _ arguments: [String], input: String, timeout: TimeInterval, folder: URL? = nil
    ) throws -> (status: Int32, output: String, errors: String) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let folder { process.currentDirectoryURL = folder }
        var environment = ProcessInfo.processInfo.environment
        // The tool can start other commands, such as node, from the folder of the tool.
        let path = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["PATH"] = "\(executable.deletingLastPathComponent().path):/opt/homebrew/bin:/usr/local/bin:\(path)"
        process.environment = environment
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        // Each pipe has its own thread, so a full pipe does not stop the command.
        let group = DispatchGroup()
        var output = Data(), errors = Data()
        DispatchQueue.global().async(group: group) { output = stdout.fileHandleForReading.readDataToEndOfFile() }
        DispatchQueue.global().async(group: group) { errors = stderr.fileHandleForReading.readDataToEndOfFile() }
        DispatchQueue.global().async {
            try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try? stdin.fileHandleForWriting.close()
        }
        if group.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            group.wait()
            throw EngineError("The \(executable.lastPathComponent) command did not answer in time. Try again.")
        }
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self), String(decoding: errors, as: UTF8.self))
    }
}
