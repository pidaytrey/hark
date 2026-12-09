import Foundation

/// Turns raw Whisper output into the text that gets pasted.
enum TextProcessor {
    static func process(_ raw: String) -> String {
        let settings = Settings.shared
        var text = stripArtifacts(raw)
        if text.isEmpty { return "" }
        if settings.removeFillers { text = removeFillers(text) }
        if settings.aiPolish, !settings.ollamaModel.isEmpty, text.count < 6000,
           let polished = Ollama.polish(text, model: settings.ollamaModel) {
            text = polished
        }
        text = applyPairs(text, Settings.pairs(settings.replacements))
        text = applyPairs(text, Settings.pairs(settings.snippets))
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replace(_ text: String, _ pattern: String, _ template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return text }
        return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }

    /// Whisper marks non-speech as [BLANK_AUDIO], (music), ♪ and so on.
    static func stripArtifacts(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\r", with: "")
        text = replace(text, "\\[[^\\]\\n]{0,40}\\]", "")
        text = replace(text, "\\((?:[a-z ]*)(?:music|silence|applause|inaudible|blank|laughs|laughter|sighs|coughs|noise)(?:[a-z ]*)\\)", "")
        text = text.replacingOccurrences(of: "♪", with: "")
        // Whisper breaks lines per segment; join them into flowing text.
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        text = lines.joined(separator: " ")
        text = replace(text, "[ \\t]{2,}", " ")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func removeFillers(_ input: String) -> String {
        var text = replace(input, "\\b(?:u+m+|u+h+m*|e+rm+|h+m{2,})\\b[,.]?\\s*", "")
        text = replace(text, "\\s+([,.!?;:])", "$1")
        text = replace(text, "^[,.;:\\s]+", "")
        text = replace(text, "[ \\t]{2,}", " ")
        // Re-capitalize sentence starts that lost their first word.
        var out = ""
        var capitalizeNext = true
        for ch in text {
            if capitalizeNext, ch.isLetter {
                out += String(ch).uppercased()
                capitalizeNext = false
            } else {
                out.append(ch)
                if ch == "." || ch == "!" || ch == "?" { capitalizeNext = true }
                else if !ch.isWhitespace { capitalizeNext = false }
            }
        }
        return out
    }

    /// Whole-phrase, case-insensitive replacement ("spoken => written").
    static func applyPairs(_ input: String, _ pairs: [(String, String)]) -> String {
        var text = input
        for (spoken, written) in pairs {
            let pattern = "(?<![\\w])" + NSRegularExpression.escapedPattern(for: spoken) + "(?![\\w])"
            text = replace(text, pattern, NSRegularExpression.escapedTemplate(for: written))
        }
        return text
    }
}

/// Optional polish pass through a model already installed in the local Ollama.
enum Ollama {
    static let base = "http://127.0.0.1:11434"

    static func models() -> [String] {
        var request = URLRequest(url: URL(string: base + "/api/tags")!)
        request.timeoutInterval = 2
        guard let data = try? Transcriber.send(request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["models"] as? [[String: Any]] else { return [] }
        return models.compactMap { $0["name"] as? String }.sorted()
    }

    static func polish(_ text: String, model: String) -> String? {
        let system = """
            You clean up dictated text. Fix punctuation, capitalization and obvious mis-hearings. \
            Remove filler words, stutters and false starts. When the speaker corrects themselves \
            ("at five, no, six"), keep only the correction. Do not add, answer, summarize or rephrase \
            anything else, and keep the speaker's wording. Reply with the cleaned text only.
            """
        let payload: [String: Any] = [
            "model": model, "stream": false, "think": false,
            "options": ["temperature": 0],
            "messages": [["role": "system", "content": system], ["role": "user", "content": text]],
        ]
        var request = URLRequest(url: URL(string: base + "/api/chat")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        guard let data = try? Transcriber.send(request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = json["message"] as? [String: Any],
              var reply = message["content"] as? String else {
            Log.write("ollama: polish failed, keeping the unpolished text")
            return nil
        }
        if let end = reply.range(of: "</think>") { reply = String(reply[end.upperBound...]) }
        reply = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        // A reply far longer or shorter than the input means the model went off script.
        let ratio = Double(reply.count) / Double(max(1, text.count))
        guard !reply.isEmpty, ratio > 0.5, ratio < 1.4 else {
            Log.write("ollama: reply length looked wrong (ratio \(ratio)), keeping the unpolished text")
            return nil
        }
        return reply
    }
}
