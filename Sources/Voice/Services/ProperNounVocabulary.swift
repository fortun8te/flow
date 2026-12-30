// ProperNounVocabulary.swift
//
// Builds and persists a user-specific proper-noun vocabulary that gets fed into the polish prompt and the
// EntityFreezer.
//
// Sources of vocabulary (in priority order):
//   1. Manually added terms (UserDefaults, future settings UI)
//   2. Frequently-appearing capitalized n-grams in past dictations
//   3. macOS Contacts first/last names (defer — needs permission)
//   4. A seed list of common brands/products (Wispr Flow, ChatGPT, Claude…)
//
// The auto-learning step runs after each dictation is polished — it
// scans the FINAL text for capitalized words that appeared 2+ times
// across the user's last 50 dictations and weren't already known. This
// way the model "learns" the user's frequent proper nouns without
// requiring manual setup.

import Foundation

public enum ProperNounVocabulary {
    private static let key = "userProperNouns"
    private static let maxTerms = 600

    /// Seed terms — common brands, products, people, places the model
    /// commonly mangles or that have unusual casing. Aggregated from
    /// multi-source research; entries are deduped at runtime.
    private static let seedTerms: [String] = [
        // ── App-specific
        "Wispr Flow", "Voice",

        // ── AI / ML products & companies
        "ChatGPT", "Claude", "OpenAI", "Anthropic", "Gemini", "DeepMind",
        "Google DeepMind", "Meta AI", "Mistral", "Llama", "Mixtral",
        "Qwen", "DeepSeek", "Stable Diffusion", "Midjourney", "DALL-E",
        "Whisper", "Parakeet", "Hugging Face", "GPT-4", "GPT-4o",
        "Claude 3.5 Sonnet", "Sonnet", "Opus", "Haiku",
        "Llama 3", "Phi-3", "Gemma",
        // ── AI models (current generation, mid-2026)
        "Qwen3", "Qwen 3", "Qwen2.5", "Qwen 2.5", "Qwen-3", "Qwen3-235B",
        "Qwen3 Coder", "Qwen3 Instruct", "Qwen3-VL", "Qwen3 Max",
        "GLM", "GLM-4", "GLM-4.5", "GLM-4.6", "GLM-4.7", "GLM-Air",
        "Kimi", "Kimi K2", "Moonshot", "Yi", "Yi-34B",
        "DeepSeek-V3", "DeepSeek-R1", "DeepSeek V3.1", "DeepSeek-Coder",
        "MiniCPM", "MiniCPM-V", "LFM", "LFM-2", "LFM-2.5",
        "Phi-4", "Phi-3.5", "Gemma 2", "Gemma 3",
        "Llama 4", "Llama 3.3", "Llama 3.2", "Llama-3.1",
        "Claude 4", "Claude 4.5", "Claude 4.6", "Claude 4.7",
        "Claude Opus 4", "Claude Sonnet 4", "Claude Haiku 4",
        "GPT-5", "GPT-5 Turbo", "o1", "o3", "o4-mini", "GPT-OSS", "gpt-oss-20b",
        "Grok-3", "Grok-4", "Nova", "Command R+", "Reka",
        // ── Inference providers / hosts
        "Cerebras", "Groq", "Together AI", "Fireworks", "Replicate",
        "Modal", "RunPod", "Lambda Labs", "vast.ai", "OpenRouter",
        "LM Studio", "Jan", "vLLM", "llama.cpp", "Ollama",
        // ── ML infra terms
        "MoE", "Mixture of Experts", "MCP", "Model Context Protocol",
        "RAG", "LoRA", "QLoRA", "GGUF", "GPTQ", "AWQ", "FP8", "BF16",

        // ── Dev tools, IDEs, editors
        "Cursor", "VS Code", "Visual Studio Code", "IntelliJ", "PyCharm",
        "WebStorm", "Xcode", "Vim", "Neovim", "Emacs", "Sublime Text",
        "Atom", "Zed", "Fleet", "Android Studio",

        // ── Productivity / collaboration
        "Linear", "Notion", "Slack", "Discord", "Telegram", "WhatsApp",
        "Microsoft Teams", "Zoom", "Figma", "Sketch", "Framer", "Miro",
        "Asana", "Trello", "ClickUp", "Jira", "Confluence",
        "Obsidian", "Roam", "Logseq", "Bear", "Things 3", "Todoist",
        "Anki", "Reminders",

        // ── Cloud / hosting / infra
        "AWS", "Amazon Web Services", "GCP", "Google Cloud", "Azure",
        "Cloudflare", "Vercel", "Netlify", "Heroku", "DigitalOcean",
        "Fly.io", "Render", "Railway", "Supabase", "Firebase",
        "Akamai", "Fastly", "CloudFront",

        // ── Databases
        "PostgreSQL", "Postgres", "MongoDB", "Redis", "SQLite", "MySQL",
        "DynamoDB", "Snowflake", "BigQuery", "Elasticsearch", "Kafka",
        "Cassandra", "CockroachDB", "PlanetScale", "Neon", "Turso",

        // ── Programming languages
        "Swift", "Rust", "TypeScript", "JavaScript", "Python", "Kotlin",
        "Go", "Java", "C++", "C#", "Objective-C", "Ruby", "PHP", "Scala",
        "Elixir", "Erlang", "Haskell", "OCaml", "Lua", "Dart", "Zig",
        "Groovy", "Perl",

        // ── Frameworks
        "React", "React Native", "Vue", "Vue.js", "Svelte", "SvelteKit",
        "Solid.js", "Angular", "Next.js", "Nuxt.js", "Nuxt", "Remix",
        "Astro", "Qwik", "Express.js", "FastAPI", "Django", "Flask",
        "Rails", "Spring", "Laravel", "Phoenix", "Bun", "Deno",
        "Node.js", "Tailwind", "Tailwind CSS", "Bootstrap", "Chakra",
        "Material UI", "shadcn", "Radix",

        // ── DevOps / tools
        "Docker", "Kubernetes", "Terraform", "Ansible", "Pulumi",
        "GitHub", "GitHub Actions", "GitLab", "Bitbucket", "Vercel",
        "Nginx", "Apache", "HAProxy", "Caddy", "Grafana", "Prometheus",
        "Datadog", "Sentry", "PagerDuty", "Mixpanel", "Amplitude",
        "PostHog", "LaunchDarkly", "Segment",

        // ── JS ecosystem
        "npm", "Yarn", "pnpm", "Bun", "Vite", "Webpack", "Rollup",
        "esbuild", "Turbopack", "Lodash", "Zod", "tRPC", "GraphQL",
        "Apollo", "Prisma", "Drizzle",

        // ── Operating systems / shells
        "iOS", "iPadOS", "watchOS", "tvOS", "visionOS", "macOS",
        "Windows", "Linux", "Ubuntu", "Debian", "Arch", "Arch Linux",
        "Fedora", "CentOS", "Alpine", "NixOS",
        "Bash", "Zsh", "Fish", "PowerShell",

        // ── Browsers
        "Chrome", "Safari", "Firefox", "Edge", "Arc", "Brave",
        "DuckDuckGo", "Vivaldi", "Opera",

        // ── Apple ecosystem
        "iPhone", "iPad", "iPad Pro", "iPad Air", "iPad mini",
        "MacBook", "MacBook Air", "MacBook Pro", "iMac", "Mac Pro",
        "Mac mini", "Mac Studio", "Apple Watch", "AirPods", "AirPods Pro",
        "Vision Pro", "Apple TV", "iCloud", "iMessage", "FaceTime",
        "AirDrop", "Handoff", "Continuity", "M1", "M2", "M3", "M4",

        // ── Streaming / media
        "Spotify", "Netflix", "YouTube", "YouTube Music", "Apple Music",
        "Tidal", "SoundCloud", "Twitch", "Vimeo", "TikTok", "Instagram",
        "Threads", "Mastodon", "Bluesky", "Reddit", "Pinterest",

        // ── Big tech
        "Apple", "Google", "Microsoft", "Meta", "Amazon", "Nvidia",
        "Intel", "AMD", "Tesla", "SpaceX", "Boeing", "Samsung",
        "Sony", "LG", "Xiaomi", "Huawei", "OnePlus",

        // ── Fintech / commerce
        "Stripe", "Square", "PayPal", "Venmo", "Cash App", "Robinhood",
        "Coinbase", "Kraken", "Binance", "Plaid", "Shopify", "Etsy",

        // ── Cryptocurrencies & tickers
        "Bitcoin", "BTC", "Ethereum", "ETH", "Solana", "SOL", "Cardano",
        "ADA", "Polkadot", "DOT", "Avalanche", "AVAX", "Chainlink", "LINK",
        "Polygon", "MATIC", "Dogecoin", "DOGE", "Litecoin", "LTC",

        // ── Currency codes
        "USD", "EUR", "GBP", "JPY", "CAD", "AUD", "CHF", "CNY", "INR",
        "KRW", "SEK", "NOK", "DKK", "HKD", "SGD", "MXN", "BRL", "RUB",

        // ── Music artists with non-obvious spellings
        "The Weeknd", "Beyoncé", "Drake", "Kendrick Lamar", "Taylor Swift",
        "Playboi Carti", "Travis Scott", "Frank Ocean", "Childish Gambino",
        "Tyler the Creator", "SZA", "Doja Cat", "Billie Eilish",
        "Bad Bunny", "Rosalía", "Olivia Rodrigo", "The 1975",
        "Arctic Monkeys", "Radiohead", "Tame Impala",

        // ── Sports figures
        "LeBron James", "Steph Curry", "Stephen Curry", "Kevin Durant",
        "Lionel Messi", "Cristiano Ronaldo", "Kylian Mbappé", "Erling Haaland",
        "Patrick Mahomes", "Tom Brady", "Lewis Hamilton", "Max Verstappen",

        // ── Tech personalities (founders / CEOs)
        "Elon Musk", "Sam Altman", "Dario Amodei", "Demis Hassabis",
        "Sundar Pichai", "Satya Nadella", "Tim Cook", "Jeff Bezos",
        "Mark Zuckerberg", "Jensen Huang", "Lisa Su", "Yann LeCun",
        "Geoffrey Hinton", "Andrej Karpathy", "Andrew Ng",

        // ── Cities (tricky spellings)
        "Reykjavik", "São Paulo", "Phuket", "Melbourne", "Edinburgh",
        "Dubai", "Bangkok", "Copenhagen", "Amsterdam", "Stockholm", "Oslo",
        "Helsinki", "Warsaw", "Prague", "Budapest", "Vienna", "Istanbul",
        "Athens", "Cairo", "Nairobi", "Cape Town", "Johannesburg",
        "Mumbai", "Delhi", "Bangalore", "Hyderabad", "Shanghai", "Beijing",
        "Shenzhen", "Seoul", "Singapore", "Hong Kong", "Tokyo", "Kyoto",
        "Sydney", "Lagos", "Toronto", "Vancouver", "Montreal", "Quebec",
        "San Francisco", "Los Angeles", "New York", "Chicago", "Miami",
        "Austin", "Denver", "Seattle", "Portland", "Mexico City",

        // ── Common acronyms (should stay all caps)
        "API", "URL", "URI", "JSON", "XML", "YAML", "HTML", "CSS", "SQL",
        "REST", "GraphQL", "gRPC", "JWT", "OAuth", "SSO", "SaaS", "PaaS",
        "IaaS", "CRUD", "MVC", "MVP", "MVVM", "ORM", "REPL", "CLI", "GUI",
        "TUI", "AI", "ML", "LLM", "RAG", "NLP", "CV", "GPU", "CPU", "TPU",
        "RAM", "ROM", "SSD", "HDD", "USB", "USB-C", "HDMI", "GPS", "NFC",
        "IoT", "SDK", "IDE", "VPN", "DNS", "SSL", "TLS", "TCP", "UDP",
        "HTTP", "HTTPS", "FTP", "SSH", "IP", "MAC", "LAN", "WAN", "WiFi",
        "Wi-Fi", "Bluetooth", "OLED", "LCD", "LED", "QR", "PDF", "CSV",
        "CEO", "CTO", "CFO", "COO", "VP", "PM", "QA", "UX", "UI",
        "ASAP", "FYI", "ETA", "TBH", "IDK", "DM", "NAS", "PC",

        // ── Common first names (preserve casing)
        "Maya", "Mia", "Nathan", "Sophia", "Aiden", "Liam", "Olivia",
        "Daniel", "John", "Jane", "Sarah", "Alex", "Sam",
        "Emma", "Noah", "Ava", "Ethan", "Isabella", "Mason",
        "Lucas", "Charlotte", "Logan", "Amelia", "Oliver", "Harper",
        "Jacob", "Evelyn", "James", "Abigail", "Benjamin", "Emily",
        "Henry", "Madison", "Sebastian", "Avery", "William", "Ella",
        "Elijah", "Scarlett", "Carter", "Grace", "Owen", "Chloe",
        "Jackson", "Victoria", "Caleb", "Riley", "Ryan", "Aria",
        "Asher", "Lily", "Christopher", "Aubrey", "Joshua", "Zoey",
        "Andrew", "Penelope", "Theodore", "Lila", "David", "Layla",
        "Joseph", "Mila", "Mateo", "Nora", "Jonathan", "Hazel",
        // International names ASR commonly mishandles
        "Aaliyah", "Aarav", "Aiko", "Akira", "Ananya", "Anya",
        "Arjun", "Carlos", "Catalina", "Chloé", "Diego", "Elena",
        "Fatima", "Gabriel", "Hiroshi", "Inés", "Isla", "Javier",
        "Jin", "José", "Juan", "Khalid", "Léa", "Lucia",
        "Mariana", "Mohammed", "Mohamed", "Nikolai", "Priya",
        "Rafael", "Ravi", "Santiago", "Sofia", "Tariq", "Yuki",
        "Yusuf", "Zara", "Zoe",

        // ── Additional big-tech / enterprise brands
        "ServiceNow", "Workday", "Atlassian", "Confluence", "Asana",
        "Monday", "Airtable", "HubSpot", "Salesforce", "SAP",
        "Oracle", "IBM", "Cisco", "Adobe", "Broadcom", "Qualcomm",
        "AMD", "ASML", "Arm", "Snowflake", "Databricks", "Cloudera",
        "Splunk", "New Relic", "Datadog", "Sentry", "PagerDuty",
        "LaunchDarkly", "Segment", "Mixpanel", "Amplitude",
        "Heap", "LogRocket", "Dynatrace", "AppDynamics", "Elastic",

        // ── More streaming / media / social
        "Disney+", "Hulu", "HBO Max", "Apple TV+", "Peacock",
        "Paramount+", "Crunchyroll", "Funimation", "Shudder",
        "Vimeo", "Pinterest", "Quora", "Substack", "Medium",
        "Patreon", "OnlyFans", "Discord Nitro",

        // ── AI / ML companies expanded
        "Stability AI", "Perplexity", "Scale AI", "Together AI",
        "Replicate", "Modal", "RunwayML", "Twelve Labs", "Descript",
        "Synthesia", "Loom", "Krea", "Suno", "ElevenLabs", "Pika",
        "Genesis", "Black Forest Labs", "Cohere", "AI21 Labs",
        "Inflection", "xAI", "Grok", "Pi", "Character AI",

        // ── More design / creative tools
        "Webflow", "Wix", "Squarespace", "Carrd", "Framer Sites",
        "Penpot", "Affinity", "CorelDRAW", "Procreate", "Canva",
        "Photopea", "Krita", "Inkscape", "GIMP",

        // ── Payment / fintech expanded
        "Adyen", "Braintree", "Wise", "Razorpay", "Gumroad",
        "FastSpring", "Paddle", "Recurly", "Chargebee",
        "Mercury", "Brex", "Ramp",

        // ── DevOps tools expanded
        "Jenkins", "CircleCI", "Travis CI", "BuildKite", "Drone",
        "Spinnaker", "ArgoCD", "Pulumi", "Ansible", "Chef", "Puppet",
        "Vagrant", "Packer", "CloudFormation",

        // ── Email / communication expanded
        "ProtonMail", "Tutanota", "Fastmail", "HEY", "Superhuman",
        "Spark", "Outlook", "Thunderbird", "Twilio", "SendGrid",
        "Mailgun", "Postmark", "Mailchimp", "ConvertKit", "Klaviyo",
    ]

    static let excludedTermsKey = "voice.dictionaryExcludedTerms"

    static func excludedTerms(defaults: UserDefaults = .standard) -> Set<String> {
        Set((defaults.stringArray(forKey: excludedTermsKey) ?? []).map { $0.lowercased() })
    }

    static func preferredSpellingTerms() -> [String] {
        customTerms() + UserDictionary.terms()
    }

    /// Ambiguous ones stay out: "cloud" (iCloud), "codecs", "Kimmy", "vella" alone.
    static let heardNameFixes: [(heard: String, written: String)] = [
        ("whisper flow", "Wispr Flow"), ("whisperflow", "Wispr Flow"), ("whispr flow", "Wispr Flow"),
        ("wisper flow", "Wispr Flow"), ("whispr", "Wispr"),
        ("quen", "Qwen"), ("qwen", "Qwen"),
        ("zen tro", "Zentro"), ("zen-tro", "Zentro"), ("zentro", "Zentro"),
        ("t three", "T3"), ("t three code", "T3 Code"),
        ("claude code", "Claude Code"), ("clod code", "Claude Code"), ("clockcode", "Claude Code"),
        ("lumi o", "Lumio"), ("lumio", "Lumio"),
        ("vella app", "VELA app"), ("vella engine", "VELA engine"), ("vella speaker", "VELA speaker"),
        ("vella speakers", "VELA speakers"),
        ("orb ix", "Orbix"), ("orbiks", "Orbix"), ("orbeks", "Orbix"),
        ("orbicks", "Orbix"), ("orb icks", "Orbix"),
        ("ornith", "Ornith"), ("or nith", "Ornith"),
        ("para keet", "Parakeet"),
        ("zen throw", "Zentro"), ("zen trow", "Zentro"), ("zentrow", "Zentro"),
        ("clawed code", "Claude Code"),
        ("code ex", "Codex"),
        ("clean shot", "CleanShot"),
        ("anti gravity", "Antigravity"),
        ("t3 code", "T3 Code"),
        ("fluid speech pro", "Fluid Speech Pro"),
        ("chat gpt", "ChatGPT"),
        ("vairo", "Vyro"),
        ("solvagens", "subagents"),
        ("whisper now", "WhisperNow"),
        ("con4", "Qwen 4"), ("con 4", "Qwen 4"), ("quinn 4", "Qwen 4"), ("quen 4", "Qwen 4"), ("qwen4", "Qwen 4"),
        ("xhot", "XHigh"), ("x-hot", "XHigh"), ("x hot", "XHigh"), ("x high", "XHigh"), ("x-high", "XHigh"),
        ("hugging phase", "Hugging Face"), ("hugging face", "Hugging Face"), ("hugging faces", "Hugging Face"),
        ("mini cpm5", "MiniCPM5"), ("mini cpm 5", "MiniCPM5"), ("mini cpm", "MiniCPM"),
        ("tail scale", "Tailscale"),
        ("dose one", "DOSE1"), ("dose 1", "DOSE1"),
    ]

    /// Every one-word name Flow knows without having learned it, lowercase.
    static let builtInNames: Set<String> = Set((seedTerms + heardNameFixes.map(\.written))
        .filter { !$0.contains(" ") }.map { $0.lowercased() })

    /// "mcp", "api": letters said one by one, never a misspelling of a word.
    static func isAbbreviation(_ word: String) -> Bool {
        capsAbbreviations.contains { $0.caseInsensitiveCompare(word) == .orderedSame }
    }

    private static let heardNameLock = NSLock()
    nonisolated(unsafe) private static var heardNameCache: (store: URL, revision: Int, regex: NSRegularExpression?, map: [String: String])?

    /// Rebuilt when the learned list changes, so a new fix applies on the next dictation.
    private static func heardNameRules(learned: AutoDictionary = .shared) -> (regex: NSRegularExpression?, map: [String: String]) {
        let revision = learned.currentRevision
        heardNameLock.lock(); defer { heardNameLock.unlock() }
        if let cache = heardNameCache, cache.store == learned.storeURL, cache.revision == revision { return (cache.regex, cache.map) }
        var map = Dictionary(heardNameFixes.map { ($0.heard, $0.written) }, uniquingKeysWith: { a, _ in a })
        for key in learned.conflictingReplacementTriggers() { map.removeValue(forKey: key) }
        for fix in learned.liveReplacements() { map[fix.heard] = fix.written }
        let alternatives = map.keys.sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
            .map { NSRegularExpression.escapedPattern(for: $0).replacingOccurrences(of: " ", with: "[ ]") }
            .joined(separator: "|")
        let regex = try? NSRegularExpression(pattern: #"(?<![\p{L}\p{N}_./@-])(?:"# + alternatives + #")(?![\p{L}\p{N}_/@-])"#,
                                             options: .caseInsensitive)
        heardNameCache = (learned.storeURL, revision, regex, map)
        return (regex, map)
    }

    static let capsAbbreviations: [String] = ["ASAP", "FYI", "ETA", "TBH", "IDK", "API", "UI", "MCP", "NAS", "PC",
                                              "GPU", "AI", "DM"]

    /// Writes each capsAbbreviations entry in capitals. A spaced or dotted run only counts when every
    /// letter is separated, so "a sap" is left alone.
    static func applyCapsAbbreviations(_ text: String, terms: [String] = capsAbbreviations) -> String {
        var result = text
        for term in terms {
            let spaced = term.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "[ .]")
            let pattern = #"(?<![\p{L}\p{N}])(?:"# + NSRegularExpression.escapedPattern(for: term) + "|" + spaced
                + #"(?:\.(?=\s+(?-i:\p{Ll})))?)(?![\p{L}\p{N}])"#
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { continue }
            let mutable = NSMutableString(string: result)
            for match in regex.matches(in: result, range: NSRange(location: 0, length: mutable.length)).reversed() {
                let found = mutable.substring(with: match.range)
                if found != term { mutable.replaceCharacters(in: match.range, with: term) }
            }
            result = mutable as String
        }
        return result
    }

    /// Links, emails and code stay as they are.
    static func applyHeardNameFixes(_ text: String) -> String {
        applyHeardNameFixesUsing(text, learned: .shared)
    }

    static func applyHeardNameFixesUsing(_ text: String, learned: AutoDictionary) -> String {
        let fixed = applyExactHeardNameFixes(text, learned: learned)
        return applySoundAlikeNames(fixed, terms: current() + learned.liveNames())
    }

    // MARK: - Sound-alike multi-word names

    /// Safe by construction: the first word must be heard exactly, every other word must sound the same (`soundKey`),
    /// and single words never match.
    static func applySoundAlikeNames(_ text: String, terms: [String]) -> String {
        let candidates = soundAlikeTerms(terms)
        guard !candidates.isEmpty, !text.isEmpty else { return text }
        let ns = text as NSString
        let tokens = wordPattern.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard tokens.count >= 2 else { return text }
        let words = tokens.map { ns.substring(with: $0.range) }
        let lowered = words.map { $0.lowercased() }
        let result = NSMutableString(string: text)
        var replacements: [(NSRange, String)] = []
        var i = 0
        while i < words.count {
            var advanced = false
            for term in candidates[lowered[i]] ?? [] where i + term.words.count <= words.count {
                let span = i..<(i + term.words.count)
                // Only whitespace between the words, so "Hugging. Phase" or code is left alone.
                let range = NSRange(location: tokens[span.lowerBound].range.location,
                                    length: NSMaxRange(tokens[span.upperBound - 1].range) - tokens[span.lowerBound].range.location)
                let original = ns.substring(with: range)
                guard original.allSatisfy({ $0.isLetter || $0 == " " || $0 == "'" || $0 == "’" }) else { continue }
                let heard = Array(lowered[span])
                // "the" proves nothing: "the end" and "the window" have the same key as "The Weeknd".
                guard heard == term.words || (!LearnedWordRules.functionWords.contains(heard[0])
                    && zip(heard.dropFirst(), term.keys.dropFirst()).allSatisfy({ soundKey($0) == $1 })) else { continue }
                if original != term.written { replacements.append((range, term.written)) }
                i += term.words.count
                advanced = true
                break
            }
            if !advanced { i += 1 }
        }
        for (range, written) in replacements.reversed() { result.replaceCharacters(in: range, with: written) }
        return result as String
    }

    private struct SoundAlikeTerm { let written: String; let words: [String]; let keys: [String] }
    private static let wordPattern = try! NSRegularExpression(pattern: #"[\p{L}'’]+"#)
    private static let soundAlikeLock = NSLock()
    nonisolated(unsafe) private static var soundAlikeCache: (terms: [String], map: [String: [SoundAlikeTerm]])?

    private static func soundAlikeTerms(_ terms: [String]) -> [String: [SoundAlikeTerm]] {
        soundAlikeLock.lock(); defer { soundAlikeLock.unlock() }
        if let cache = soundAlikeCache, cache.terms == terms { return cache.map }
        var map: [String: [SoundAlikeTerm]] = [:]
        for term in Set(terms) {
            let words = term.split(separator: " ").map(String.init)
            guard words.count >= 2, words.count <= 4,
                  words.allSatisfy({ $0.count >= 2 && $0.allSatisfy(\.isLetter) }) else { continue }
            let lowered = words.map { $0.lowercased() }
            map[lowered[0], default: []].append(SoundAlikeTerm(written: term, words: lowered, keys: lowered.map(soundKey)))
        }
        for key in map.keys { map[key]?.sort { $0.words.count > $1.words.count } }
        soundAlikeCache = (terms, map)
        return map
    }

    /// A small phonetic key: same key means the words sound alike in English ("phase"/"face",
    /// "flo"/"flow", "kode"/"code"). Short on purpose; it is only compared inside a known name.
    static func soundKey(_ word: String) -> String {
        var s = word.lowercased().filter(\.isLetter)
        for (a, b) in [("ph", "f"), ("ck", "k"), ("wh", "w"), ("gh", ""), ("kn", "n"), ("wr", "r"), ("qu", "kw"), ("x", "ks")] {
            s = s.replacingOccurrences(of: a, with: b)
        }
        var out = ""
        let chars = Array(s)
        for (i, c) in chars.enumerated() {
            var m: Character = c
            if c == "c" { m = (i + 1 < chars.count && "eiy".contains(chars[i + 1])) ? "s" : "k" }
            else if c == "z" { m = "s" } else if c == "q" { m = "k" } else if c == "v" { m = "f" }
            if "aeiouyhw".contains(m) { if i == 0 { out.append("a") }; continue }
            if out.last != m { out.append(m) }
        }
        return out
    }

    private static func applyExactHeardNameFixes(_ text: String, learned: AutoDictionary) -> String {
        let rules = heardNameRules(learned: learned)
        let heardNameMap = rules.map
        guard let regex = rules.regex else { return text }
        let ns = text as NSString
        guard regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) != nil else { return text }
        let frozen = EntityFreezer.freeze(text, mode: .minimal)
        let result = NSMutableString(string: frozen.text)
        for match in regex.matches(in: frozen.text, range: NSRange(location: 0, length: result.length)).reversed() {
            let heard = result.substring(with: match.range)
            if let written = heardNameMap[heard.lowercased()], heard != written {
                result.replaceCharacters(in: match.range, with: written)
            }
        }
        let corrected = result as String
        return corrected == frozen.text ? text : EntityFreezer.unfreeze(corrected, entities: frozen.entities)
    }

    /// True when a dictionary entry can restore a spelling. Pasted snippets that ended up in the list (a sentence, an
    /// email address, a link) are not spellings either. Such entries still reach the recognizer and the cleanup model
    /// as vocabulary; they are only kept out of this replacement.
    static func restoresSpelling(_ term: String) -> Bool {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 40, trimmed.contains(where: \.isUppercase) else { return false }
        guard !trimmed.contains("@"), !trimmed.contains("://"), !trimmed.contains("\n") else { return false }
        return trimmed.split(whereSeparator: \.isWhitespace).count <= 4
    }

    /// Restore the spelling already present. An entry never substitutes a different heard word.
    /// Misheard names (`heardNameFixes`) are written correctly first.
    static func applyPreferredSpelling(_ text: String, terms: [String]) -> String {
        let text = applyCapsAbbreviations(TypoRepair.applyLearnedSpelling(applyHeardNameFixes(text)))
        var spelling: [String: String] = [:]
        for term in terms where restoresSpelling(term) {
            let key = term.lowercased()
            if spelling[key] == nil { spelling[key] = term }
        }
        guard !spelling.isEmpty else { return text }
        let alternatives = spelling.keys.sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
            .map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        let pattern = #"(?<![\p{L}\p{N}_])(?:"# + alternatives + #")(?![\p{L}\p{N}_])"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return text }
        let frozen = EntityFreezer.freeze(text, mode: .minimal)
        let result = NSMutableString(string: frozen.text)
        let whole = NSRange(location: 0, length: result.length)
        for match in regex.matches(in: frozen.text, range: whole).reversed() {
            let heard = result.substring(with: match.range)
            if let preferred = spelling[heard.lowercased()], heard != preferred {
                result.replaceCharacters(in: match.range, with: preferred)
            }
        }
        let corrected = result as String
        return corrected == frozen.text ? text : EntityFreezer.unfreeze(corrected, entities: frozen.entities)
    }

    /// The user-learned / manually-added custom terms only — NOT the
    /// built-in seed dictionary. This is what the Settings UI manages and
    /// what gets STRONG priority in ASR vocabulary boosting. Sorted +
    /// deduped (case-insensitively); persisted in UserDefaults under `key`.
    public static func customTerms() -> [String] {
        let stored = (UserDefaults.standard.array(forKey: key) as? [String] ?? []) + AutoDictionary.shared.liveNames()
        // Case-insensitive dedupe, preserving first-seen casing.
        let excluded = excludedTerms()
        var seen = Set<String>()
        var unique: [String] = []
        for term in stored {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            if !excluded.contains(lower), seen.insert(lower).inserted {
                unique.append(trimmed)
            }
        }
        unique.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return unique
    }

    /// Get the current vocabulary (manual + learned + seed).
    public static func current() -> [String] {
        let stored = customTerms()
        let excluded = excludedTerms()
        // Merge seed terms in case fresh install / cleared defaults.
        // User terms are never cut by the cap; seeds fill what is left.
        let longestFirst: (String, String) -> Bool = { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
        let user = Array(Set(stored)).sorted(by: longestFirst)
        let userSet = Set(user)
        let seeds = Set(seedTerms).subtracting(userSet).filter { !excluded.contains($0.lowercased()) }.sorted(by: longestFirst)
        var merged = user + seeds.prefix(max(0, maxTerms - user.count))
        merged.sort(by: longestFirst)   // longest first for prefix-match priority
        return merged
    }

    /// Add a manually-entered term.
    public static func add(_ term: String) {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var stored = UserDefaults.standard.array(forKey: key) as? [String] ?? []
        if !excludedTerms().contains(trimmed.lowercased()), !stored.contains(trimmed) {
            stored.append(trimmed)
            UserDefaults.standard.set(stored, forKey: key)
            print("[VOICE-VOCAB] added: \(trimmed)")
        }
    }

    /// Remove a learned/custom term and persist. Case-insensitive so it
    /// reliably removes whatever `customTerms()` surfaced to the UI.
    public static func remove(_ term: String) {
        let target = term.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty else { return }
        AutoDictionary.shared.remove(written: target)
        var stored = UserDefaults.standard.array(forKey: key) as? [String] ?? []
        let before = stored.count
        stored.removeAll { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == target }
        if stored.count != before {
            UserDefaults.standard.set(stored, forKey: key)
            print("[VOICE-VOCAB] removed: \(term)")
        }
    }

    /// Learn proper nouns from a polished dictation. Called after each
    /// successful polish. Heuristic: capitalized multi-letter words that
    /// aren't at sentence starts, aren't common English words, and
    /// appeared before.
    public static func learnFrom(_ polishedText: String, previousDictations: [String]) {
        let candidates = extractCandidates(from: polishedText)
        guard !candidates.isEmpty else { return }

        // Only promote terms that appeared in at least one prior dictation.
        // This avoids learning random one-off names from a single rant.
        var counter: [String: Int] = [:]
        for prior in previousDictations {
            let priorCandidates = extractCandidates(from: prior)
            for c in priorCandidates {
                counter[c, default: 0] += 1
            }
        }

        let stored = Set(customTerms().map { $0.lowercased() })
        let excluded = excludedTerms()
        let seeds = Set(seedTerms.map { $0.lowercased() })
        for c in candidates where !excluded.contains(c.lowercased()) {
            // Need ≥2 prior appearances to qualify as a recurring term.
            guard (counter[c] ?? 0) >= 2 else { continue }
            guard !stored.contains(c.lowercased()), !seeds.contains(c.lowercased()) else { continue }
            AutoDictionary.shared.observeRecurringName(c, context: polishedText)
        }
    }

    /// Extract candidate proper nouns from text. A candidate is:
    ///   - 3+ letters
    ///   - first letter uppercase, rest mixed
    ///   - NOT a common English word at sentence start
    ///   - NOT all-uppercase (acronyms handled separately)
    private static func extractCandidates(from text: String) -> [String] {
        // Pattern: capitalized word, possibly multi-word (TitleCase chains).
        let pattern = #"\b[A-Z][a-z]{2,}(?:\s+[A-Z][a-z]+)?\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))

        // Filter out words that appear immediately after a sentence boundary
        // (".", "!", "?", or start of string) — they may just be sentence
        // starts, not proper nouns.
        var candidates: [String] = []
        for match in matches {
            let r = match.range
            let word = ns.substring(with: r)
            // Skip if this is sentence-initial.
            if r.location == 0 { continue }
            let prevChar = ns.substring(with: NSRange(location: r.location - 1, length: 1))
            if prevChar == " " {
                if r.location >= 2 {
                    let prev2 = ns.substring(with: NSRange(location: r.location - 2, length: 1))
                    if [".", "!", "?", "\n"].contains(prev2) { continue }
                }
            } else if [".", "!", "?", "\n"].contains(prevChar) {
                continue
            }
            if commonWords.contains(word.lowercased()) { continue }
            candidates.append(word)
        }
        return Array(Set(candidates))
    }

    /// Conservative stoplist — words that are commonly capitalized at
    /// sentence start but aren't proper nouns. Keeps the learning step
    /// from polluting the vocabulary with "The", "However", etc.
    private static let commonWords: Set<String> = [
        "the", "and", "but", "also", "however", "yes", "no", "okay",
        "hey", "well", "actually", "maybe", "probably", "definitely",
        "today", "tomorrow", "yesterday", "now", "then", "this", "that",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "may", "june", "july",
        "august", "september", "october", "november", "december",
    ]
}
