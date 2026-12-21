import Cocoa
import AVFoundation
import Carbon.HIToolbox
import Security
import Vision

// MARK: - 常量
// 服务名必须与 Info.plist 中 NSPortName 一致
let SERVICE_NAME = "WordLookup"
let WIN_W: CGFloat = 448
let PAD_H: CGFloat = 22
let TOP_PAD: CGFloat = 34
let BOT_PAD: CGFloat = 16
/// 底部追问条高度 + 与正文的间距
let ASK_BAR_H: CGFloat = 30
let ASK_GAP: CGFloat = 6

// MARK: - 调试日志
func dlog(_ msg: String) {
    let path = "/tmp/wordlookup.log"
    let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(msg)\n"
    guard let data = line.data(using: .utf8) else { return }
    if let fh = FileHandle(forWritingAtPath: path) {
        fh.seekToEndOfFile()
        fh.write(data)
        fh.closeFile()
    } else {
        try? data.write(to: URL(fileURLWithPath: path))
    }
}

// MARK: - 通用工具
func s(_ a: Any?) -> String {
    if let x = a as? String { return x }
    if let x = a as? NSNumber { return x.stringValue }
    return ""
}
func dictArr(_ a: Any?) -> [[String: Any]] {
    if let x = a as? [[String: Any]] { return x }
    if let x = a as? [String: Any] { return [x] }
    return []
}
func strArr(_ a: Any?) -> [String] {
    if let x = a as? [String] { return x }
    if let x = a as? String { return [x] }
    return []
}
func stripTags(_ raw: String) -> String {
    var t = raw
    t = t.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
    let map = ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'", "&nbsp;": " "]
    for (k, v) in map { t = t.replacingOccurrences(of: k, with: v) }
    return t.trimmingCharacters(in: .whitespacesAndNewlines)
}
func hasCJK(_ text: String) -> Bool {
    for u in text.unicodeScalars {
        if (0x4E00...0x9FFF).contains(u.value) || (0x3400...0x4DBF).contains(u.value) { return true }
    }
    return false
}
func isLatinWord(_ text: String) -> Bool {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty, !hasCJK(t) else { return false }
    let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-'’ .")
    return t.unicodeScalars.allSatisfy { allowed.contains($0) }
}
func wordCount(_ text: String) -> Int {
    text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).count
}
func isCJKScalar(_ v: Unicode.Scalar) -> Bool {
    (0x4E00...0x9FFF).contains(v.value) || (0x3400...0x4DBF).contains(v.value)
}

/// 去掉紧跟汉字的拼音串，如「诚意 chéngyì;」→「诚意;」
/// 逐 token 处理，避免正则只能吃掉第一个音节的问题
func stripPinyin(_ text: String) -> String {
    let pinyinSet = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZāáǎàēéěèīíǐìōóǒòūúǔùǖǘǚǜüńňǹḿ0123456789")
    // … 必须在内：牛津原文用 U+2026 而非常规句点，否则「bǎ…」会被当成非拼音整体保留
    let punct = CharacterSet(charactersIn: ";,.:!?()（）；，。、▸•·—–…")
    // 纯字母 token 也可能是英文虚词，不能一律当拼音剥离
    let stopWords: Set<String> = [
        "the", "a", "an", "and", "or", "of", "in", "on", "at", "to", "for", "with",
        "by", "from", "as", "is", "are", "was", "were", "be", "been", "being",
        "that", "this", "these", "those", "it", "its", "if", "then", "than", "so",
        "but", "not", "no", "can", "will", "would", "should", "could", "may", "might",
        "have", "has", "had", "do", "does", "did", "one", "sb", "sth", "esp", "etc"
    ]

    /// 判断 out 末尾是否处于「可接拼音」的汉字语境（允许隔着省略号）
    func tailIsChinese(_ prev: String) -> Bool {
        guard let last = prev.unicodeScalars.last else { return false }
        if isCJKScalar(last) { return true }
        if last == "…" || last == "." {
            let trimmed = String(prev.dropLast())
            if let l2 = trimmed.unicodeScalars.last, isCJKScalar(l2) { return true }
        }
        return false
    }

    var out: [String] = []
    for tok in text.components(separatedBy: " ") {
        let core = tok.trimmingCharacters(in: punct)
        let isPlainLetters = !core.isEmpty && core.unicodeScalars.allSatisfy { pinyinSet.contains($0) }
        let isPinyin = isPlainLetters && !stopWords.contains(core.lowercased())

        if isPinyin, let prev = out.last, tailIsChinese(prev) {
            // 把 token 尾部的标点接回去，音节本身丢弃
            if let idx = tok.firstIndex(where: {
                guard let sc = $0.unicodeScalars.first else { return true }
                return !pinyinSet.contains(sc)
            }) {
                out[out.count - 1] = prev + String(tok[idx...])
            }
            continue
        }
        out.append(tok)
    }
    return out.joined(separator: " ")
}

// MARK: - 系统本地词典（离线，牛津英汉汉英）
typealias DCSCopyTextDefinitionFn = @convention(c) (CFTypeRef?, CFString, _NSRange) -> Unmanaged<CFString>?

let dcsHandle = dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_NOW)
let dcsFn: DCSCopyTextDefinitionFn? = {
    guard let h = dcsHandle, let sym = dlsym(h, "DCSCopyTextDefinition") else { return nil }
    return unsafeBitCast(sym, to: DCSCopyTextDefinitionFn.self)
}()

struct LocalDef {
    var exists = false
    var word = ""
    var phonBrE = ""
    var phonAmE = ""
    var body = ""
}

/// 全大写短词（RAG / LLM / SFT）几乎都是缩写，词典会把它小写化后匹配到普通词
func isAcronymQuery(_ q: String) -> Bool {
    let s = q.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !hasCJK(s), s.count >= 2, s.count <= 8 else { return false }
    return s == s.uppercased() && s != s.lowercased()
}

func localDefine(_ query: String) -> LocalDef {
    var d = LocalDef()
    guard let fn = dcsFn else { return d }
    let ns = query as NSString
    guard ns.length > 0, ns.length < 200 else { return d }
    guard let res = fn(nil, query as CFString, _NSRange(location: 0, length: ns.length)) else { return d }
    let raw = res.takeRetainedValue() as String
    guard !raw.isEmpty else { return d }

    // 英文查询却返回中文词条 → 属于串条，丢弃
    if !hasCJK(query) {
        let head = String(raw.prefix(24))
        if hasCJK(head) { return d }
    }

    // 全大写缩写（RAG / LLM / SFT）被小写化后匹配到不相干的普通词（rag = 破布）→ 丢弃
    if isAcronymQuery(query) {
        let headword = raw.components(separatedBy: " | ").first ?? ""
        if !headword.isEmpty, headword != query {
            dlog("local dict cross-hit dropped: \(query) -> \(headword)")
            return d
        }
    }

    d.exists = true

    let parts = raw.components(separatedBy: " | ")
    if parts.count >= 3 {
        d.word = parts[0]
        for seg in parts[1].components(separatedBy: ", ") {
            if seg.hasPrefix("BrE ") { d.phonBrE = String(seg.dropFirst(4)) }
            else if seg.hasPrefix("AmE ") { d.phonAmE = String(seg.dropFirst(4)) }
        }
        d.body = parts[2...].joined(separator: " | ")
    } else if parts.count == 2 {
        d.word = parts[0]
        d.body = parts[1]
    } else {
        let comps = raw.components(separatedBy: " ")
        d.word = comps.first ?? query
        d.body = comps.dropFirst().joined(separator: " ")
    }
    d.body = stripPinyin(d.body)
    // 中文词条解析后 body 可能仍以拼音开头，如「shāngyù 名 商业信誉。」
    if let r = d.body.range(of: "^[a-zA-Zāáǎàēéěèīíǐìōóǒòūúǔùüńňǹḿ]+[0-9]?\\s+",
                           options: .regularExpression) {
        d.body.removeSubrange(r)
    }
    return d
}

// MARK: - 网络
enum Net {
    static let encSet: CharacterSet = {
        var cs = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return cs
    }()

    static func get(_ urlStr: String, timeout: TimeInterval = 6) -> Data? {
        guard let url = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        var out: Data?
        let sem = DispatchSemaphore(value: 0)
        let task = URLSession.shared.dataTask(with: req) { data, _, _ in
            out = data
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + timeout + 2) == .timedOut { task.cancel(); return nil }
        return out
    }

    static func build(_ base: String, _ params: [(String, String)]) -> String {
        let q = params.map { k, v in
            let ek = k.addingPercentEncoding(withAllowedCharacters: encSet) ?? k
            let ev = v.addingPercentEncoding(withAllowedCharacters: encSet) ?? v
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
        return base + (q.isEmpty ? "" : "?" + q)
    }
}

// MARK: - 有道词典
struct CollinsItem {
    var pos = ""
    var posTip = ""
    var tran = ""
    var exEn = ""
    var exCn = ""
    var prof = ""
}

struct Youdao {
    var has = false
    var phonUS = ""
    var phonUK = ""
    var trans: [(String, String)] = []          // (词性, 释义)
    var specials: [(String, [String])] = []     // (学科, 术语)
    var collins: [CollinsItem] = []
    var examples: [(String, String)] = []
    var webTrans: [(String, String)] = []       // (领域, 释义)
    var ee: [String] = []
}

let POS_MAP: [String: String] = [
    "n.": "名", "v.": "动", "vt.": "及物", "vi.": "不及物", "adj.": "形", "adv.": "副",
    "prep.": "介", "conj.": "连", "pron.": "代", "num.": "数", "art.": "冠", "int.": "叹",
    "abbr.": "缩", "aux.": "助"
]

func splitPOS(_ text: String) -> (String, String) {
    let pattern = "^\\s*(n|v|vt|vi|adj|adv|prep|conj|pron|num|art|int|abbr|aux)\\.\\s*"
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return ("", text) }
    let ns = text as NSString
    if let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) {
        let tag = ns.substring(with: m.range).trimmingCharacters(in: .whitespaces)
        let rest = ns.substring(from: m.range.length)
        return (tag, rest)
    }
    return ("", text)
}

func parseYoudao(_ query: String) -> Youdao {
    var y = Youdao()
    let url = Net.build("https://dict.youdao.com/jsonapi", [("q", query)])
    guard let data = Net.get(url), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return y
    }

    // 基础词条
    if let ec = obj["ec"] as? [String: Any] {
        for w in dictArr(ec["word"]) {
            if y.phonUS.isEmpty { y.phonUS = s(w["usphone"]) }
            if y.phonUK.isEmpty { y.phonUK = s(w["ukphone"]) }
            for grp in dictArr(w["trs"]) {
                for tr in dictArr(grp["tr"]) {
                    if let l = tr["l"] as? [String: Any] {
                        for line in strArr(l["i"]) {
                            let clean = stripTags(line)
                            if clean.isEmpty { continue }
                            let (pos, body) = splitPOS(clean)
                            y.trans.append((POS_MAP[pos.lowercased()] ?? pos, body))
                        }
                    }
                }
            }
        }
    }

    // 专业释义（最有价值的一块）
    if let sp = obj["special"] as? [String: Any] {
        for item in dictArr(sp["entries"]) {
            for entry in dictArr(item["entry"]) {
                let major = s(entry["major"])
                var terms: [String] = []
                for t in dictArr(entry["trs"]) {
                    if let tr = t["tr"] as? [String: Any] {
                        let nat = stripTags(s(tr["nat"]))
                        if !nat.isEmpty { terms.append(nat) }
                    }
                }
                if !terms.isEmpty { y.specials.append((major, terms)) }
            }
        }
    }

    // 柯林斯双解
    if let col = obj["collins"] as? [String: Any] {
        for ce in dictArr(col["collins_entries"]) {
            guard let entries = ce["entries"] as? [String: Any] else { continue }
            for e in dictArr(entries["entry"]) {
                for te in dictArr(e["tran_entry"]) {
                    var item = CollinsItem()
                    if let pe = te["pos_entry"] as? [String: Any] {
                        item.pos = s(pe["pos"])
                        item.posTip = s(pe["pos_tips"])
                    }
                    item.tran = stripTags(s(te["tran"]))
                    item.prof = s(te["prof"])
                    if let es = te["exam_sents"] as? [String: Any], let first = dictArr(es["sent"]).first {
                        item.exEn = stripTags(s(first["eng_sent"]))
                        item.exCn = stripTags(s(first["chn_sent"]))
                    }
                    if !item.tran.isEmpty { y.collins.append(item) }
                }
            }
        }
    }

    // 双语例句
    if let bp = obj["blng_sents_part"] as? [String: Any] {
        for p in dictArr(bp["sentence-pair"]) {
            let en = stripTags(s(p["sentence"]))
            let cn = stripTags(s(p["sentence-translation"]))
            if !en.isEmpty && !cn.isEmpty { y.examples.append((en, cn)) }
            if y.examples.count >= 4 { break }
        }
    }

    // 网络释义
    if let wt = obj["web_trans"] as? [String: Any] {
        outer: for w in dictArr(wt["web-translation"]) {
            for t in dictArr(w["trans"]) {
                let v = stripTags(s(t["value"]))
                if v.isEmpty || v.lowercased() == query.lowercased() { continue }
                var field = ""
                if let cls = t["cls"] as? [String: Any], let c = strArr(cls["cl"]).first { field = c }
                y.webTrans.append((field, v))
                if y.webTrans.count >= 6 { break outer }
            }
        }
    }

    // 英英释义
    if let ee = obj["ee"] as? [String: Any], let w = ee["word"] as? [String: Any] {
        for t in dictArr(w["trs"]) {
            let pos = s(t["pos"])
            for tr in dictArr(t["tr"]) {
                if let l = tr["l"] as? [String: Any] {
                    let line = stripTags(s(l["i"]))
                    if !line.isEmpty { y.ee.append(pos.isEmpty ? line : "\(pos) \(line)") }
                }
            }
        }
    }

    y.has = !(y.trans.isEmpty && y.collins.isEmpty && y.specials.isEmpty && y.examples.isEmpty && y.webTrans.isEmpty)
    return y
}

// MARK: - 百科（百度百科 / 维基百科）
/// 词典查不到、又不属于 AI 语境的中文概念词，用百科给一段定义
struct BaikeEntry {
    var title = ""
    var summary = ""
    var source = ""
    var url = ""
}

enum Baike {
    /// 组织、机构、行政区划属专有名词，词条价值低且易错配，不查百科
    private static let properSuffix = [
        "公司", "集团", "股份", "有限", "控股", "银行", "保险", "证券", "基金",
        "大学", "学院", "中学", "小学", "医院", "研究院", "研究所", "交易所",
        "出版社", "电视台", "日报", "委员会", "市政府", "管理局", "法院", "检察院"
    ]

    static func isProperNoun(_ t: String) -> Bool {
        if properSuffix.contains(where: { t.hasSuffix($0) }) { return true }
        if t.count <= 6, let last = t.last, "省市县区镇乡村州盟旗".contains(last) { return true }
        return false
    }

    /// 中文、非专有名词、非长句才走百科
    static func shouldTry(_ q: String) -> Bool {
        let t = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasCJK(t), t.count >= 2, t.count <= 24 else { return false }
        return !isProperNoun(t)
    }

    static func fetch(_ q: String) -> BaikeEntry? {
        if let b = baidu(q) { return b }
        return wiki(q)
    }

    /// 百度百科开放接口：返回 title / desc / abstract，abstract 通常 200~500 字
    private static func baidu(_ q: String) -> BaikeEntry? {
        let url = Net.build("https://baike.baidu.com/api/openapi/BaikeLemmaCardApi",
                            [("scope", "103"), ("format", "json"), ("appid", "379020"),
                             ("bk_key", q), ("bk_length", "600")])
        // 接口对连续请求会返回空壳（title 为空），重试一次即可
        for _ in 0..<2 {
            if let d = Net.get(url, timeout: 6),
               let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                let title = (o["title"] as? String) ?? ""
                let abs = ((o["abstract"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let desc = ((o["desc"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let body = abs.isEmpty ? desc : abs
                if !title.isEmpty, !body.isEmpty, matches(q, title) {
                    return BaikeEntry(title: title, summary: tidy(body),
                                      source: "百度百科", url: (o["url"] as? String) ?? "")
                }
                if !title.isEmpty || !body.isEmpty { return nil }
            }
            Thread.sleep(forTimeInterval: 0.6)
        }
        return nil
    }

    /// 维基百科：大陆网络通常不可达，超时给短，失败即放弃
    private static func wiki(_ q: String) -> BaikeEntry? {
        let url = Net.build("https://zh.wikipedia.org/w/api.php",
                            [("action", "query"), ("format", "json"), ("prop", "extracts"),
                             ("exintro", "1"), ("explaintext", "1"), ("redirects", "1"),
                             ("variant", "zh-cn"), ("titles", q)])
        guard let d = Net.get(url, timeout: 2.5),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let q1 = o["query"] as? [String: Any],
              let pages = q1["pages"] as? [String: Any] else { return nil }
        for (_, v) in pages {
            guard let p = v as? [String: Any] else { continue }
            let title = (p["title"] as? String) ?? ""
            let body = ((p["extract"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if p["missing"] != nil || title.isEmpty || body.isEmpty { continue }
            guard matches(q, title) else { continue }
            return BaikeEntry(title: title, summary: tidy(body),
                              source: "维基百科",
                              url: "https://zh.wikipedia.org/wiki/" +
                                   (title.addingPercentEncoding(withAllowedCharacters: Net.encSet) ?? title))
        }
        return nil
    }

    /// 词条标题与查询的字符覆盖率，挡住「Transformer → 变形女」这类误配
    private static func matches(_ q: String, _ title: String) -> Bool {
        if title == q || title.contains(q) || q.contains(title) { return true }
        let qs = Set(q.filter { isCJKScalar($0.unicodeScalars.first!) })
        guard !qs.isEmpty else { return false }
        let hits = qs.filter { title.contains($0) }.count
        return Double(hits) / Double(qs.count) >= 0.6
    }

    /// 去掉百科正文里的引用标记与多余空白
    private static func tidy(_ raw: String) -> String {
        var t = raw
        // 只删带括号的引用标记（[1] / [12] / 【3】），裸数字是正文（如「1951 年」）
        t = t.replacingOccurrences(of: "\\[\\d+(-\\d+)?\\]|【\\d+】", with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: "\n{2,}", with: "\n", options: .regularExpression)
        if t.count > 520 {
            t = String(t.prefix(520)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - 联网检索（追问用）
/// 不依赖模型自带的联网能力：自己取搜索结果，把摘要塞进 prompt。
/// 任何 OpenAI 兼容端点都能用，行为可预期。
enum WebSearch {
    struct Hit {
        var title = ""
        var snippet = ""
        var link = ""
    }

    static func search(_ q: String, limit: Int = 5) -> [Hit] {
        let query = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        // 抓取类搜索源都看人下菜：360 会间歇性返回完全不相干的结果桶（查「向量数据库」
        // 给日本清酒站），必应对本机 egress 常年返回无关结果。所以先搜狗，再 360，最后必应，
        // 每一路都过相关性校验，不合格就换下一路
        let sg = sogou(query, limit: limit)
        if relevant(sg, query: query) { return sg }
        dlog("sogou: rejected (\(sg.count) hits)")
        for attempt in 0..<2 {
            let so = so360(query, limit: limit, variant: attempt)
            if relevant(so, query: query) { return so }
            dlog("so360 attempt \(attempt): \(so.count) hits, rejected")
        }
        let b = bing(query, limit: limit)
        if relevant(b, query: query) { return b }
        dlog("bing: rejected")
        return []
    }

    /// 结果与查询的相关性：用中文二元组 / 英文词做覆盖率，挡住「查向量数据库给清酒站」
    private static func relevant(_ hits: [Hit], query: String) -> Bool {
        guard !hits.isEmpty else { return false }
        let joined = hits.prefix(5).map { $0.title + " " + $0.snippet }.joined().lowercased()
        var grams: [String] = []
        let seps = CharacterSet(charactersIn: " \t\n，。？！,?!、:：;；\"'“”‘’()（）")
        for raw in query.components(separatedBy: seps) {
            let t = raw.trimmingCharacters(in: .whitespaces)
            guard t.count >= 2 else { continue }
            if t.unicodeScalars.contains(where: { isCJKScalar($0) }) {
                let cs = Array(t)
                if cs.count == 2 { grams.append(t) }
                for i in 0..<(cs.count - 1) { grams.append(String(cs[i...i + 1])) }
            } else if t.count >= 3 {
                grams.append(t.lowercased())
            }
        }
        let uniq = Array(Set(grams))
        guard !uniq.isEmpty else { return true }
        let hit = uniq.filter { joined.contains($0) }.count
        return Double(hit) / Double(uniq.count) >= 0.3
    }

    // MARK: 360 搜索

    /// 360 的结果块里摘要容器五花八门（res-desc / res-rich / AI 卡片），
    /// 统一剥标签取正文更稳：去掉标题、末尾「反馈」和站点名即可
    private static func so360(_ query: String, limit: Int, variant: Int = 0) -> [Hit] {
        var params: [(String, String)] = [("q", query)]
        if variant > 0 { params.append(("ie", "utf-8")) }   // 换一路参数，避开缓存桶
        let url = Net.build("https://www.so.com/s", params)
        guard let d = Net.get(url, timeout: 9),
              let html = String(data: d, encoding: .utf8) else { return [] }

        var out: [Hit] = []
        var hostUse: [String: Int] = [:]
        for body in hits("<li class=\"res-list.*?</li>", html) {
            let title = stripTags(hits("<h3[^>]*>\\s*<a[^>]*>(.*?)</a>", body).first ?? "")
            guard title.count >= 4 else { continue }

            var link = hits("<a[^>]*data-mdurl=\"([^\"]+)\"", body).first ?? ""
            if link.isEmpty,
               let href = hits("<h3[^>]*>\\s*<a[^>]*href=\"([^\"]+)\"", body).first,
               href.hasPrefix("http") {
                link = href
            }

            var text = stripTags(body)
            text = text.replacingOccurrences(of: title, with: " ")
            text = text.replacingOccurrences(of: "反馈", with: " ")
            // 部分卡片把整套 CSS 塞在块里，先砍掉再取摘要
            text = text.replacingOccurrences(of: "\\{[^}]*\\}", with: " ", options: .regularExpression)
            text = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count >= 15 else { continue }
            guard !text.lowercased().contains("webkit"), !text.contains("#mohe") else { continue }

            let host = URL(string: link)?.host ?? ""
            // 同一个站最多留两条，既防刷屏又不至于只剩一两条结果
            if !host.isEmpty {
                let used = hostUse[host, default: 0]
                if used >= 2 { continue }
                hostUse[host] = used + 1
            }
            var snippet = text
            if !host.isEmpty { snippet = snippet.replacingOccurrences(of: host, with: " ") }
            snippet = snippet.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(Hit(title: title, snippet: String(snippet.prefix(240)), link: link))
            if out.count >= limit { break }
        }
        return out
    }

    // MARK: 搜狗（移动版，服务端直出结果）
    /// 结果链接形如 ./id=...?url=<百分号编码的真实地址>，标题在 <h3> 里；
    /// 类名带构建哈希不可依赖，摘要按「标题之后到下一个结果块之前」的纯文本取
    private static func sogou(_ query: String, limit: Int) -> [Hit] {
        let url = Net.build("https://m.sogou.com/web/searchList.jsp", [("keyword", query)])
        guard let d = Net.get(url, timeout: 10),
              let html = String(data: d, encoding: .utf8) else { return [] }
        let ns = html as NSString
        guard let blockRe = try? NSRegularExpression(pattern: "class=\"vrResult",
                                                     options: [.caseInsensitive])
        else { return [] }
        let starts = blockRe.matches(in: html, range: NSRange(location: 0, length: ns.length))
            .map { $0.range.location }
        guard !starts.isEmpty else { return [] }

        var out: [Hit] = []
        var hostUse: [String: Int] = [:]
        for (i, start) in starts.enumerated() {
            let end = i + 1 < starts.count ? starts[i + 1] : min(ns.length, start + 5000)
            guard end > start else { continue }
            let block = ns.substring(with: NSRange(location: start, length: end - start))
            guard let rawTitle = hits("<h3[^>]*>(.*?)</h3>", block).first else { continue }
            let title = stripTags(rawTitle)
            guard title.count >= 4, !title.contains("大家还在搜") else { continue }

            var link = ""
            if let raw = hits("url=([^&\"']+)", block).first,
               let dec = raw.removingPercentEncoding, dec.hasPrefix("http") {
                link = dec
            }
            let host = URL(string: link)?.host ?? ""
            // 搜狗自家的聚合卡片没有正文，直接用会污染引用来源
            if host.contains("sogou.com") { continue }
            if !host.isEmpty {
                let used = hostUse[host, default: 0]
                if used >= 2 { continue }
                hostUse[host] = used + 1
            }

            var rest = block
            if let r = rest.range(of: "</h3>") { rest = String(rest[r.upperBound...]) }
            var snippet = stripTags(rest)
            for cut in ["反馈", "相关搜索", "大家还在搜", "查看更多", "上一页", "{"] {
                if let r = snippet.range(of: cut) { snippet = String(snippet[..<r.lowerBound]) }
            }
            snippet = snippet.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !host.isEmpty { snippet = snippet.replacingOccurrences(of: host, with: " ") }
            guard snippet.count >= 12 else { continue }
            out.append(Hit(title: title, snippet: String(snippet.prefix(240)), link: link))
            if out.count >= limit { break }
        }
        return out
    }

    // MARK: 必应（RSS 优先，HTML 兜底）

    private static func bing(_ query: String, limit: Int) -> [Hit] {
        let url = Net.build("https://cn.bing.com/search",
                            [("q", query), ("format", "rss"), ("count", "12")])
        if let d = Net.get(url, timeout: 9),
           let xml = String(data: d, encoding: .utf8) ?? String(data: d, encoding: .isoLatin1) {
            let hits = parseRSS(xml, limit: limit)
            if !hits.isEmpty { return hits }
        }
        let hurl = Net.build("https://cn.bing.com/search", [("q", query)])
        guard let hd = Net.get(hurl, timeout: 9),
              let html = String(data: hd, encoding: .utf8) else { return [] }
        return parseHTML(html, block: "<li class=\"b_algo\".*?</li>",
                         linkPattern: "<a[^>]*href=\"(http[^\"]+)\"",
                         titlePattern: "<h2>.*?<a[^>]*>(.*?)</a>",
                         limit: limit)
    }

    private static func hits(_ pattern: String, _ s: String) -> [String] {
        guard let re = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators])
        else { return [] }
        let ns = s as NSString
        return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).map {
            // 没有捕获组时退回整段匹配，避免 range(at:1) 越界崩溃
            $0.numberOfRanges > 1 ? ns.substring(with: $0.range(at: 1))
                                  : ns.substring(with: $0.range)
        }
    }

    /// 通用 HTML 解析：按结果块切分，块内取标题、真实链接与摘要
    private static func parseHTML(_ html: String,
                                  block: String,
                                  linkPattern: String,
                                  titlePattern: String,
                                  limit: Int) -> [Hit] {
        var out: [Hit] = []
        var seenHost = Set<String>()
        for body in hits(block, html) {
            var h = Hit()
            h.link = hits(linkPattern, body).first ?? ""
            h.title = stripTags(hits(titlePattern, body).first ?? "")
            let desc = hits("<[^>]*class=\"[^\"]*res-desc[^\"]*\"[^>]*>(.*?)</(?:p|div)>", body).first
                ?? hits("<p[^>]*>(.*?)</p>", body).first
                ?? ""
            h.snippet = stripTags(desc)
            guard h.title.count >= 4, h.snippet.count >= 12 else { continue }
            let host = URL(string: h.link)?.host ?? h.link
            guard seenHost.insert(host).inserted else { continue }
            out.append(h)
            if out.count >= limit { break }
        }
        return out
    }

    private static func parseRSS(_ xml: String, limit: Int) -> [Hit] {
        var out: [Hit] = []
        var seenHost = Set<String>()
        for item in hits("<item>(.*?)</item>", xml) {
            var h = Hit()
            h.title = stripTags(hits("<title>(.*?)</title>", item).first ?? "")
            h.link = hits("<link>(.*?)</link>", item).first ?? ""
            h.snippet = stripTags(hits("<description>(.*?)</description>", item).first ?? "")
            guard !h.title.isEmpty, !h.snippet.isEmpty else { continue }
            let host = URL(string: h.link)?.host ?? h.link
            guard seenHost.insert(host).inserted else { continue }
            out.append(h)
            if out.count >= limit { break }
        }
        return out
    }
}

// MARK: - 机器翻译（MyMemory）
func translate(_ text: String, from: String, to: String) -> String? {
    let url = Net.build("https://api.mymemory.translated.net/get", [("q", text), ("langpair", "\(from)|\(to)")])
    guard let data = Net.get(url, timeout: 8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let rd = obj["responseData"] as? [String: Any],
          let t = rd["translatedText"] as? String else { return nil }
    let clean = stripTags(t)
    if clean.isEmpty || clean.uppercased().contains("MYMEMORY WARNING") || clean.contains("QUERY LENGTH LIMIT") { return nil }
    if clean.lowercased() == text.lowercased() { return nil }
    return clean
}


// MARK: - AI 配置与缓存
enum AIConfig {
    static let dir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/WordLookup", isDirectory: true)
    static let file = dir.appendingPathComponent("config.json")

    static func load() -> [String: Any] {
        guard let d = try? Data(contentsOf: file),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
        else { return [:] }
        return o
    }

    // 密钥不明文落盘：存 macOS 钥匙串（系统级加密），config.json 只留地址与模型。
    // 登录钥匙串按应用签名做 ACL，本包用固定自签证书签名，重编后仍可静默读写。
    private static let kcService = "com.jiang.wordlookup.aiconfig"
    private static let kcAccount = "apiKey"
    /// nil = 还没读过钥匙串；.some(nil) = 已确认没有密钥
    private static var keyCache: String??

    private static func writeJSON(_ o: [String: Any]) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let d = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted]) {
            try? d.write(to: file)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
    }

    // MARK: 钥匙串读写

    private static func kcRead() -> String? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: kcService,
            kSecAttrAccount as String: kcAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let d = item as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// 写入钥匙串；空串 = 删除。返回是否成功（钥匙串异常时上层要能提示）
    @discardableResult
    static func kcWrite(_ key: String) -> Bool {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: kcService,
            kSecAttrAccount as String: kcAccount
        ]
        SecItemDelete(base as CFDictionary)
        if key.isEmpty { keyCache = .some(nil); return true }
        var add = base
        add[kSecValueData as String] = Data(key.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let st = SecItemAdd(add as CFDictionary, nil)
        guard st == errSecSuccess else {
            dlog("keychain write failed: \(st)")
            return false
        }
        keyCache = .some(key)
        return true
    }

    static var apiKey: String? {
        if let c = keyCache { return c }
        let v = (kcRead() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let k: String? = v.isEmpty ? nil : v
        keyCache = .some(k)
        return k
    }

    static var hasKey: Bool { apiKey != nil }

    /// 界面展示用：只露末 4 位
    static var maskedKey: String {
        guard let k = apiKey, k.count > 4 else { return "已配置" }
        return "…" + String(k.suffix(4))
    }

    /// 任意 OpenAI 兼容端点，完全由用户配置；留空则 AI 功能不可用
    static var baseURL: String {
        let v = (load()["baseURL"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return v.hasSuffix("/") ? String(v.dropLast()) : v
    }

    static var model: String {
        let v = (load()["model"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return v
    }

    /// 多模态（识图 / 带图追问）模型；留空沿用主模型。只有显式配置了才与主模型区分
    static var visionModel: String {
        let v = (load()["visionModel"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? model : v
    }

    static var hasCustomVisionModel: Bool {
        let v = (load()["visionModel"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !v.isEmpty
    }

    /// 图像生成 / 编辑模型（POST /images/generations），与主模型共用同一 Key；可选配置
    static var imageModel: String {
        let v = (load()["imageModel"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return v
    }

    /// 视频生成模型（POST /videos，异步任务），与主模型共用同一 Key；可选配置
    static var videoModel: String {
        let v = (load()["videoModel"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return v
    }

    /// 接口地址、模型名、密钥三者齐备才算配置完成
    static var isConfigured: Bool { hasKey && !baseURL.isEmpty && !model.isEmpty }

    /// 只写端点与模型；密钥走钥匙串，绝不进 config.json。
    /// vision / image / video 传 nil = 不改动已配置项；传空串 = 清掉
    static func save(base: String, model: String, vision: String? = nil,
                     image: String? = nil, video: String? = nil) {
        var o = load()
        let b = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if b.isEmpty { o.removeValue(forKey: "baseURL") } else { o["baseURL"] = b }
        if m.isEmpty { o.removeValue(forKey: "model") } else { o["model"] = m }
        if let v = vision {
            let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { o.removeValue(forKey: "visionModel") } else { o["visionModel"] = t }
        }
        if let v = image {
            let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { o.removeValue(forKey: "imageModel") } else { o["imageModel"] = t }
        }
        if let v = video {
            let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { o.removeValue(forKey: "videoModel") } else { o["videoModel"] = t }
        }
        writeJSON(o)
    }

    /// 写密钥到钥匙串（空串 = 清除）
    @discardableResult
    static func setKey(_ key: String) -> Bool {
        kcWrite(key.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// 兼容旧签名：同时写端点/模型与密钥（key 为空即清除）
    static func save(key: String, base: String, model: String) {
        save(base: base, model: model)
        setKey(key)
    }
}

/// 词条 -> AI 解释的本地缓存，避免重复消耗 token
enum AICache {
    private static let file = AIConfig.dir.appendingPathComponent("ai_cache.json")
    private static var store: [String: String] = {
        guard let d = try? Data(contentsOf: file),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: String]
        else { return [:] }
        return o
    }()
    private static var dirty = false

    static func key(_ q: String) -> String { q.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }

    static func get(_ q: String) -> String? {
        let v = store[key(q)]
        return (v?.isEmpty == false) ? v : nil
    }

    static func clear() {
        store.removeAll()
        dirty = true
        save()
    }

    static func set(_ q: String, _ text: String) {
        let k = key(q)
        guard !k.isEmpty, !text.isEmpty else { return }
        if store.count > 400 { store.removeAll() }   // 粗略上限，防止无限增长
        store[k] = text
        dirty = true
        save()
    }

    private static func save() {
        guard dirty else { return }
        dirty = false
        try? FileManager.default.createDirectory(at: AIConfig.dir, withIntermediateDirectories: true)
        if let d = try? JSONSerialization.data(withJSONObject: store) {
            // 必须写缓存文件；曾误写 AIConfig.file，导致清缓存时把密钥一起覆盖掉
            try? d.write(to: file)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                  ofItemAtPath: file.path)
        }
    }
}

// MARK: - Prompt
enum AIPrompt {
    static let system = """
    你是一名资深 AI 工程师和技术写作者。你的任务不是翻译，而是把用户选中的词解释清楚：\
    它在当下 AI、大模型、互联网技术语境里究竟指什么，技术机制是什么，容易和什么概念混淆。\
    读者是有技术背景、正在读英文文档或论文的中文工程师，理解力强，不需要科普腔。
    """

    static func isSentence(_ q: String) -> Bool {
        wordCount(q) > 4 || q.count > 42
    }
    static func user(_ q: String) -> String {
        if isSentence(q) {
            return """
            用户选中了一整句：\(q)

            请用中文回答：
            1. 挑出句中最多 3 个关键技术术语（优先 AI / 软件 / 互联网领域的），
               逐个说明它在技术语境中的确切含义，格式为「术语：解释」，每个术语一行，不加序号符号
            2. 最后一句话概括这句在讲什么
            硬性要求：不超过 200 字；不用 Markdown 标记；不要开场白；不要解释普通词汇。
            """
        }
        return """
        词条：\(q)

        请输出 3-5 句连贯的中文，要求：
        1. 直接说明它在当前 AI / 互联网语境中的确切含义，必要时点出技术机制或它解决什么问题
        2. 指出它通常出现在什么场景、哪类文档或产品里
        3. 若存在容易混淆的近义概念，用一句话点明区别
        4. 如果这个词本身与 AI 无关，先用一句话给本义，再说明它最可能出现在哪些技术语境
        硬性要求：不超过 180 字；不分开场白（不要「这个词指的是」这类引语）；\
        不分点罗列；不重复词典释义；不用 Markdown 标记；直接给结论。
        """
    }

    // MARK: 追问

    static let askSystem = """
    你是一名资深工程师，正在回答用户对一段划线内容的追问。\
    回答要具体、给判断，不复述用户已经看到的内容，不写客套话和开场白。
    """

    /// 追问上下文：划线原文 + 词典释义 + 已有的 AI 语境解释 +（可选）检索结果
    static func askMessages(query: String,
                            dict: String?,
                            ai: String?,
                            question: String,
                            hits: [WebSearch.Hit]) -> [[String: Any]] {
        var user = "划线内容：\(query)\n"
        if let d = dict, !d.isEmpty {
            let t = d.replacingOccurrences(of: "\n", with: " ")
            user += "\n词典释义：\(t.count > 300 ? String(t.prefix(300)) + "…" : t)\n"
        }
        if let a = ai, !a.isEmpty {
            let t = a.replacingOccurrences(of: "\n", with: " ")
            user += "\n此前给出的 AI 解释：\(t.count > 500 ? String(t.prefix(500)) + "…" : t)\n"
        }
        user += "\n用户追问：\(question)\n"

        if hits.isEmpty {
            user += """
            硬性要求：不超过 220 字；不用 Markdown 标记（不要 ** 、# 、- 列表）；\
            不分点罗列，写连贯段落；不要加 [1] 这类引用标记；\
            涉及具体数字或时间时，拿不准就说不确定，不要编造。
            """
        } else {
            user += "\n联网检索结果（按相关度排序，只能引用这些编号）：\n"
            for (i, h) in hits.enumerated() {
                user += "[\(i + 1)] \(h.title)\n\(h.snippet)\n来源：\(h.link)\n\n"
            }
            user += """
            硬性要求：不超过 220 字；不用 Markdown 标记（不要 ** 、# 、- 列表）；\
            不分点罗列，写连贯段落；采用检索结果里的事实、数字和时间，\
            在相应句子末尾标 [1][2]；检索结果没提到的不要编，直接说「检索结果未提及」。
            """
        }
        return [
            ["role": "system", "content": askSystem],
            ["role": "user", "content": user]
        ]
    }

    /// 带图追问：文本部分同 askMessages，user content 改为 text + image_url（需多模态模型）。
    /// 用于「当前结果是截图识别而来」的场景，模型能直接看原图
    static func askMessagesWithImage(query: String, dict: String?, ai: String?,
                                     question: String, hits: [WebSearch.Hit],
                                     imagePNG: Data) -> [[String: Any]] {
        var m = askMessages(query: query, dict: dict, ai: ai, question: question, hits: hits)
        guard m.count >= 2 else { return m }
        let userText = m[1]["content"] as? String ?? ""
        let textPart: [String: Any] = ["type": "text", "text": userText]
        let imgPart: [String: Any] = [
            "type": "image_url",
            "image_url": ["url": "data:image/png;base64," + imagePNG.base64EncodedString()]
        ]
        m[1]["content"] = [textPart, imgPart]
        return m
    }
}

// MARK: - 流式请求
final class AIStreamer: NSObject, URLSessionDataDelegate {
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var pending = Data()
    private var full = ""
    private var finished = false

    var onDelta: ((String) -> Void)?
    var onDone: ((String?) -> Void)?

    func start(query: String) {
        start(messages: [
            ["role": "system", "content": AIPrompt.system],
            ["role": "user", "content": AIPrompt.user(query)]
        ])
    }

    /// 通用入口：追问等场景直接传完整 messages；model 缺省用主模型，带图时传视觉模型
    func start(messages: [[String: Any]],
               maxTokens: Int = 520,
               temperature: Double = 0.3,
               model: String? = nil) {
        let selectedModel = model ?? AIConfig.model
        guard let key = AIConfig.apiKey, !key.isEmpty,
              !AIConfig.baseURL.isEmpty, !selectedModel.isEmpty,
              let url = URL(string: AIConfig.baseURL + "/chat/completions")
        else {
            DispatchQueue.main.async { self.onDone?(nil) }
            return
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 40
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")

        let body: [String: Any] = [
            "model": selectedModel,
            "stream": true,
            "temperature": temperature,
            "max_tokens": maxTokens,
            "messages": messages
        ]
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else {
            DispatchQueue.main.async { self.onDone?(nil) }
            return
        }
        req.httpBody = payload

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 40
        cfg.timeoutIntervalForResource = 60
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        session = s
        let t = s.dataTask(with: req)
        task = t
        dlog("AI request start: \(messages.count) msgs")
        t.resume()
    }

    func cancel() {
        task?.cancel()
        session?.invalidateAndCancel()
        task = nil
        session = nil
    }

    private func finish(_ text: String?) {
        if finished { return }
        finished = true
        session?.finishTasksAndInvalidate()
        let snapshot = text
        DispatchQueue.main.async { self.onDone?(snapshot) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        pending.append(data)
        // 只处理到最后一个换行，保证 UTF-8 多字节字符不被截断
        guard let lastNL = pending.lastIndex(of: 0x0A) else { return }
        let ready = pending[pending.startIndex...lastNL]
        pending = Data(pending[pending.index(after: lastNL)...])
        guard let text = String(data: ready, encoding: .utf8) else { return }

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" {
                finish(full.isEmpty ? nil : full)
                return
            }
            guard let d = payload.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let choices = obj["choices"] as? [[String: Any]],
                  let delta = choices.first?["delta"] as? [String: Any],
                  let piece = delta["content"] as? String,
                  !piece.isEmpty
            else { continue }
            full += piece
            let snapshot = full
            DispatchQueue.main.async { self.onDelta?(snapshot) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let e = error {
            dlog("AI stream ended with error: \(e.localizedDescription)")
            finish(full.isEmpty ? nil : full)
        } else {
            finish(full.isEmpty ? nil : full)
        }
    }
}

// MARK: - AI 解释入口
final class AIExplain {
    static let shared = AIExplain()
    private var streamer: AIStreamer?

    func cancel() {
        streamer?.cancel()
        streamer = nil
    }

    /// 有缓存直接回调完整结果，不走网络
    func ask(_ query: String,
             onDelta: @escaping (String) -> Void,
             onDone: @escaping (String?) -> Void) {
        cancel()
        if let cached = AICache.get(query) {
            dlog("AI cache hit: \(query.prefix(30))")
            onDone(cached)
            return
        }
        let s = AIStreamer()
        streamer = s
        s.onDelta = { onDelta($0) }
        s.onDone = { [weak self] text in
            if let t = text, !t.isEmpty { AICache.set(query, t) }
            self?.streamer = nil
            onDone(text)
        }
        s.start(query: query)
    }
}

// MARK: - 截图识别（无法选中文本时）

extension NSImage {
    /// 转 PNG
    func pngData() -> Data? {
        guard let tiff = tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}

/// 等比缩到限定框内（不放大），用于面板顶部预览
func shotThumb(_ image: NSImage, maxWidth: CGFloat, maxHeight: CGFloat) -> NSImage {
    let s = image.size
    guard s.width > 0, s.height > 0 else { return image }
    let k = min(maxWidth / s.width, maxHeight / s.height, 1)
    let n = NSSize(width: max(1, (s.width * k).rounded()), height: max(1, (s.height * k).rounded()))
    let out = NSImage(size: n)
    out.lockFocus()
    NSGraphicsContext.current?.imageInterpolation = .high
    image.draw(in: NSRect(origin: .zero, size: n), from: .zero, operation: .copy, fraction: 1)
    out.unlockFocus()
    return out
}

/// 截图识别文本规范化：多行合并为空格（作为 query 送查词/翻译，不保留排版换行）
func normalizeShotText(_ raw: String) -> String {
    raw.replacingOccurrences(of: "\r\n", with: "\n")
        .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
        .joined(separator: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

/// 交互式框选截图：调系统 screencapture（-i 选区），取消 / 无权限返回 nil
enum Screenshot {
    static func captureInteractive(completion: @escaping (NSImage?) -> Void) {
        if !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
            DispatchQueue.main.async {
                let a = NSAlert()
                a.messageText = "需要「屏幕录制」权限才能截图识别"
                a.informativeText = "系统设置 → 隐私与安全性 → 屏幕录制，勾选「查词翻译」后重试。首次勾选后通常需重开本应用。"
                a.addButton(withTitle: "去设置")
                a.addButton(withTitle: "取消")
                if a.runModal() == .alertFirstButtonReturn,
                   let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                    NSWorkspace.shared.open(u)
                }
                completion(nil)
            }
            return
        }
        let path = NSTemporaryDirectory() + "wl_shot_\(Int(Date().timeIntervalSince1970 * 1000)).png"
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-i", "-o", "-t", "png", path]
            do {
                try p.run()
            } catch {
                dlog("screencapture launch failed: \(error.localizedDescription)")
                DispatchQueue.main.async { completion(nil) }
                return
            }
            p.waitUntilExit()
            defer { try? FileManager.default.removeItem(atPath: path) }
            guard p.terminationStatus == 0,
                  let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let img = NSImage(data: data) else {
                dlog("screencapture cancelled or failed status=\(p.terminationStatus)")
                DispatchQueue.main.async { completion(nil) }
                return
            }
            DispatchQueue.main.async { completion(img) }
        }
    }
}

/// 本地 OCR（Vision 框架）：不耗 token、离线可用；作为多模态模型失败 / 无 Key 时的兜底
enum VisionOCR {
    static func recognize(_ image: NSImage) -> String {
        var rect = NSRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return "" }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.recognitionLanguages = ["zh-Hans", "en-US"]
        req.usesLanguageCorrection = true
        do {
            try VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
        } catch {
            return ""
        }
        let lines = (req.results ?? []).compactMap { o -> (CGFloat, CGFloat, String)? in
            guard let t = o.topCandidates(1).first?.string,
                  !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return (o.boundingBox.midY, o.boundingBox.minX, t)
        }.sorted { a, b in
            // 先上后下；同一行（基线差 < 2%）再从左到右
            abs(a.0 - b.0) > 0.02 ? a.0 > b.0 : a.1 < b.1
        }
        return lines.map { $0.2 }.joined(separator: " ")
    }
}

/// 多模态识别：把截图交给视觉模型，严格转录图中文字
enum AIVision {
    static let ocrPrompt = """
    你是 OCR 引擎。把图片中所有可见文字原样逐字转录出来（保持原语言和阅读顺序，多行之间换行）。
    只输出转录出的文字本身：不要解释、不要加引号、不要 Markdown、不要翻译。
    如果图中没有任何文字，只输出：（无文字）
    """

    /// completion(text, error)；text 为空串表示图中无文字
    static func recognize(_ png: Data, completion: @escaping (String?, String?) -> Void) {
        guard let key = AIConfig.apiKey, !key.isEmpty else { completion(nil, "未配置 Key"); return }
        guard !AIConfig.baseURL.isEmpty else { completion(nil, "未配置接口地址"); return }
        let visionModel = AIConfig.visionModel
        guard !visionModel.isEmpty else { completion(nil, "未配置模型"); return }
        guard let url = URL(string: AIConfig.baseURL + "/chat/completions") else {
            completion(nil, "接口地址格式错误"); return
        }
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let user: [[String: Any]] = [
            ["type": "text", "text": ocrPrompt],
            ["type": "image_url", "image_url": ["url": "data:image/png;base64," + png.base64EncodedString()]]
        ]
        let body: [String: Any] = [
            "model": visionModel,
            "stream": false,
            "temperature": 0,
            "max_tokens": 800,
            "messages": [["role": "user", "content": user]]
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: req) { data, resp, err in
            if let e = err { completion(nil, "网络错误：\(e.localizedDescription)"); return }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard let d = data,
                  let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else {
                completion(nil, "HTTP \(code)"); return
            }
            guard code == 200 else {
                let emsg = ((j["error"] as? [String: Any])?["message"] as? String)
                    ?? String(decoding: d.prefix(160), as: UTF8.self)
                completion(nil, "HTTP \(code)：\(emsg)"); return
            }
            let msg = (j["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any]
            var text = ""
            if let s = msg?["content"] as? String {
                text = s
            } else if let arr = msg?["content"] as? [[String: Any]] {
                text = arr.compactMap { $0["text"] as? String }.joined()
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.contains("（无文字）") || text.contains("(无文字)") { text = "" }
            dlog("vision OCR model=\(AIConfig.visionModel) chars=\(text.count)")
            completion(text, nil)
        }.resume()
    }
}

/// 一轮追问
struct AskTurn {
    var question = ""
    var answer: String?
    var loading = false
    var failed = false
    var webUsed = false
    var webFailed = false
    var sources: [(String, String)] = []   // (标题, 链接)
}

// MARK: - 结果模型
struct LookupResult {
    var query = ""
    var local: LocalDef?
    var youdao: Youdao?
    var translation: String?
    /// 百科定义（中文概念词、词典无解时）
    var baike: BaikeEntry?
    /// 针对划线内容的追问记录
    var asks: [AskTurn] = []
    /// 英式 / 美式读音地址（单词、短语、句子统一走 TTS 接口）
    var audioUK: URL?
    var audioUS: URL?
    var pending = true
    var onlineTried = false
    // AI 语境解释
    var ai: String?
    var aiLoading = false
    var aiFailed = false
    var aiDisabled = false
    // 截图识别来源（无法选中文本时）：原图 + 识别状态
    var shot: NSImage?
    var shotPending = false
    var shotError: String?
}

// MARK: - 引擎
enum Engine {
    static func run(query raw: String,
                    onUpdate: @escaping (LookupResult) -> Void) {
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = LookupResult(query: query)

        // 第一层：本地词典，毫秒级
        let local = localDefine(query)
        if local.exists {
            result.local = local
            onUpdate(result)
        }

        // 第二层：网络词典 + 翻译
        DispatchQueue.global(qos: .userInitiated).async {
            var r = result
            r.onlineTried = true

            let needTranslate: Bool
            let srcLang: String
            let dstLang: String
            if hasCJK(query) {
                needTranslate = true
                srcLang = "zh-CN"
                dstLang = "en"
            } else if isLatinWord(query) && wordCount(query) <= 4 {
                needTranslate = local.exists == false
                srcLang = "en"
                dstLang = "zh-CN"
            } else {
                needTranslate = true
                srcLang = "en"
                dstLang = "zh-CN"
            }

            var yd: Youdao?
            var trans: String?

            if !hasCJK(query) {
                yd = parseYoudao(query)
                if yd?.has == true { r.youdao = yd }
                // 读音不再依赖词典命中：单词 / 短语 / 句子一律给出英式、美式两个 TTS 源
                if let pair = Audio.urls(for: query) {
                    r.audioUK = pair.uk
                    r.audioUS = pair.us
                }
            }

            // 判断是否真的还需要机翻：中文词必翻；英文词已有可靠释义则跳过
            let hasChineseMeaning = local.exists
                || (yd.map { $0.has && !$0.trans.isEmpty } ?? false)
            let mustTranslate = hasCJK(query) ? true : !hasChineseMeaning
            if mustTranslate {
                trans = translate(query, from: srcLang, to: dstLang)
                r.translation = trans
            }

            r.pending = false
            DispatchQueue.main.async { onUpdate(r) }

            // 第三层：百科。中文概念词、词典与翻译都给不出定义时兜底
            if Baike.shouldTry(query), r.local?.exists != true {
                if let b = Baike.fetch(query) {
                    r.baike = b
                    DispatchQueue.main.async { onUpdate(r) }
                }
            }
        }
    }
}

// MARK: - 外观
enum ThemeMode: String, CaseIterable {
    case auto, light, dark

    static var current: ThemeMode {
        get { ThemeMode(rawValue: UserDefaults.standard.string(forKey: "themeMode") ?? "auto") ?? .auto }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "themeMode") }
    }

    var title: String {
        switch self {
        case .auto: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
}

enum Palette {
    /// 实际生效的外观：auto 时读系统，其余强制
    static var appearance: NSAppearance {
        switch ThemeMode.current {
        case .light: return NSAppearance(named: .aqua) ?? NSAppearance.currentDrawing()
        case .dark: return NSAppearance(named: .darkAqua) ?? NSAppearance.currentDrawing()
        case .auto:
            let dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSAppearance(named: dark ? .darkAqua : .aqua) ?? NSAppearance.currentDrawing()
        }
    }

    static var isDark: Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    /// 卡片底色：浅色纯白，深色近黑
    static var surface: NSColor {
        isDark ? NSColor(srgbRed: 0.117, green: 0.117, blue: 0.125, alpha: 1)
               : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1)
    }
    /// 正文：浅色近黑，深色近白（对比度均 > 15:1）
    static var primary: NSColor {
        isDark ? NSColor(srgbRed: 0.945, green: 0.945, blue: 0.953, alpha: 1)
               : NSColor(srgbRed: 0.098, green: 0.098, blue: 0.110, alpha: 1)
    }
    /// 次级（音标、词性、页脚）：浅色 #545458，深色 #B4B4BA
    static var secondary: NSColor {
        isDark ? NSColor(srgbRed: 0.706, green: 0.706, blue: 0.729, alpha: 1)
               : NSColor(srgbRed: 0.329, green: 0.329, blue: 0.345, alpha: 1)
    }
    /// 三级（提示、状态）：浅色 #6E6E73，深色 #8E8E95
    static var tertiary: NSColor {
        isDark ? NSColor(srgbRed: 0.557, green: 0.557, blue: 0.584, alpha: 1)
               : NSColor(srgbRed: 0.431, green: 0.431, blue: 0.451, alpha: 1)
    }
    static var accent: NSColor {
        isDark ? NSColor(srgbRed: 0.400, green: 0.647, blue: 1.0, alpha: 1)
               : NSColor(srgbRed: 0.055, green: 0.384, blue: 0.882, alpha: 1)
    }
    static var border: NSColor {
        isDark ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.12)
               : NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.10)
    }
    /// 引用块/例句的淡底
    static var subtleFill: NSColor {
        isDark ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.055)
               : NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.035)
    }
}

// MARK: - 渲染
struct Theme {
    static var word: NSFont { NSFont.systemFont(ofSize: 24, weight: .semibold) }
    static var phon: NSFont { NSFont.systemFont(ofSize: 12, weight: .regular) }
    static var body: NSFont { NSFont.systemFont(ofSize: 14, weight: .regular) }
    static var bodyBold: NSFont { NSFont.systemFont(ofSize: 14, weight: .semibold) }
    static var pos: NSFont { NSFont.systemFont(ofSize: 11.5, weight: .semibold) }
    static var section: NSFont { NSFont.systemFont(ofSize: 10.5, weight: .semibold) }
    static var exEn: NSFont { NSFont.systemFont(ofSize: 12.5, weight: .regular) }
    static var exCn: NSFont { NSFont.systemFont(ofSize: 12.5, weight: .regular) }
    static var tiny: NSFont { NSFont.systemFont(ofSize: 10.5, weight: .regular) }
    static var aiBody: NSFont { NSFont.systemFont(ofSize: 13.5, weight: .regular) }
}

final class Rich {
    let out = NSMutableAttributedString()

    func para(_ before: CGFloat, _ after: CGFloat, line: CGFloat) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.paragraphSpacingBefore = before
        p.paragraphSpacing = after
        p.lineSpacing = line
        p.lineBreakMode = .byWordWrapping
        return p
    }

    @discardableResult
    func add(_ text: String, font: NSFont, color: NSColor,
             before: CGFloat = 0, after: CGFloat = 0, line: CGFloat = 3,
             kern: CGFloat = 0) -> Rich {
        guard !text.isEmpty else { return self }
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: para(before, after, line: line)
        ]
        if kern != 0 { attrs[.kern] = kern }
        let chunk = text.hasSuffix("\n") ? text : text + "\n"
        out.append(NSAttributedString(string: chunk, attributes: attrs))
        return self
    }

    @discardableResult
    func blank(_ h: CGFloat = 8) -> Rich {
        add(" ", font: NSFont.systemFont(ofSize: h), color: .clear, after: 0, line: 0)
        return self
    }

    /// 追加一段自定义富文本（行内混排、可点击链接），自动补换行与段落样式
    @discardableResult
    func run(_ attr: NSAttributedString, before: CGFloat = 0, after: CGFloat = 0, line: CGFloat = 2) -> Rich {
        let m = NSMutableAttributedString(attributedString: attr)
        m.append(NSAttributedString(string: "\n"))
        m.addAttribute(.paragraphStyle,
                       value: para(before, after, line: line),
                       range: NSRange(location: 0, length: m.length))
        out.append(m)
        return self
    }
}

func isPOSLine(_ text: String) -> Bool {
    let words = text.lowercased().split(separator: " ").map(String.init)
    guard !words.isEmpty, words.count <= 4 else { return false }
    let posWords: Set<String> = [
        "noun", "verb", "adjective", "adverb", "preposition", "conjunction", "pronoun",
        "uncountable", "countable", "transitive", "intransitive", "singular", "plural",
        "abbreviation", "prefix", "suffix", "exclamation", "determiner", "numeral",
        "auxiliary", "modal", "linking", "phrasal", "and", "or", "also", "mainly"
    ]
    return words.allSatisfy { posWords.contains($0) || $0.hasSuffix(".") }
}

/// 拆出行首的词性标注，如「uncountable and countable 损伤」→ ("uncountable and countable", "损伤")
func splitPOSPrefix(_ text: String) -> (pos: String, rest: String) {
    let posWords: Set<String> = [
        "noun", "verb", "adjective", "adverb", "preposition", "conjunction", "pronoun",
        "uncountable", "countable", "transitive", "intransitive", "singular", "plural",
        "abbreviation", "prefix", "suffix", "exclamation", "determiner", "numeral",
        "auxiliary", "modal", "linking", "phrasal", "and", "or", "also", "mainly"
    ]
    let tokens = text.split(separator: " ").map(String.init)
    guard !tokens.isEmpty else { return ("", text) }
    var n = 0
    for tok in tokens {
        let w = tok.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ",.;:"))
        if posWords.contains(w) { n += 1 } else { break }
    }
    guard n > 0 else { return ("", text) }
    let pos = tokens[0..<n].joined(separator: " ")
    let rest = tokens[n...].joined(separator: " ")
    return (pos, rest)
}

func beautifyBody(_ raw: String) -> String {
    var t = raw
    t = t.replacingOccurrences(of: "▸", with: "\n· ")
    for mark in ["①", "②", "③", "④", "⑤", "⑥", "⑦", "⑧"] {
        t = t.replacingOccurrences(of: " " + mark, with: "\n" + mark)
    }
    while t.contains("\n\n") { t = t.replacingOccurrences(of: "\n\n", with: "\n") }
    return t.trimmingCharacters(in: .whitespacesAndNewlines)
}

// MARK: - 音标行（英 / 美 各自带发音按钮）

let SAY_SCHEME = "wl-say"

/// 两个口音的音标；本地牛津优先，其次有道。缺失的一侧返回空串
func phoneticIPA(_ r: LookupResult) -> (uk: String, us: String) {
    var uk = "", us = ""
    if let l = r.local {
        if !l.phonBrE.isEmpty { uk = "/\(l.phonBrE)/" }
        if !l.phonAmE.isEmpty { us = "/\(l.phonAmE)/" }
    }
    if uk.isEmpty, us.isEmpty, let y = r.youdao {
        if !y.phonUK.isEmpty { uk = "/\(y.phonUK)/" }
        if !y.phonUS.isEmpty { us = "/\(y.phonUS)/" }
    }
    return (uk, us)
}

func sayLink(_ accent: Accent) -> URL? {
    URL(string: "\(SAY_SCHEME)://\(accent.key)")
}

/// attachment 不继承文字颜色，图标得先按当前配色染好
func speakerIcon(_ color: NSColor, pointSize: CGFloat = 10.5) -> NSAttributedString? {
    let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
    guard let base = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(cfg) else { return nil }
    let size = base.size
    let tinted = NSImage(size: size, flipped: false) { rect in
        base.draw(in: rect)
        color.set()
        rect.fill(using: .sourceAtop)
        return true
    }
    let att = NSTextAttachment()
    att.image = tinted
    att.bounds = NSRect(x: 0, y: -1.5, width: size.width, height: size.height)
    return NSAttributedString(attachment: att)
}

/// 「英 /a/ 🔊    美 /b/ 🔊」—— 按钮跟在各自音标后面；某侧没有音标时只留标签和按钮
func pronunciationLine(_ ipa: (uk: String, us: String),
                       label: NSColor, phon: NSColor) -> NSAttributedString {
    let line = NSMutableAttributedString()
    let items: [(Accent, String)] = [(.uk, ipa.uk), (.us, ipa.us)]
    for (i, item) in items.enumerated() {
        if i > 0 {
            line.append(NSAttributedString(string: "        ",
                                           attributes: [.font: Theme.phon]))
        }
        let accent = item.0
        guard let link = sayLink(accent) else { continue }
        line.append(NSAttributedString(string: accent.title, attributes: [
            .font: Theme.pos, .foregroundColor: label, .link: link
        ]))
        if !item.1.isEmpty {
            line.append(NSAttributedString(string: " " + item.1, attributes: [
                .font: Theme.phon, .foregroundColor: phon, .link: link
            ]))
        }
        if let icon = speakerIcon(phon) {
            let m = NSMutableAttributedString(attributedString: icon)
            m.addAttribute(.link, value: link, range: NSRange(location: 0, length: m.length))
            line.append(NSAttributedString(string: " ", attributes: [.font: Theme.phon]))
            line.append(m)
        }
    }
    return line
}

func buildContent(_ r: LookupResult) -> NSAttributedString {
    let c = Rich()
    let accent = Palette.accent
    let label = Palette.primary
    let second = Palette.secondary
    let tertiary = Palette.tertiary

    // ---- 截图识别来源：顶部缩略图（识别出的文字作为 query 继续走词典/AI 链路） ----
    if let shot = r.shot {
        c.add("截图识别", font: Theme.section, color: accent, after: 4, kern: 0.6)
        let th = shotThumb(shot, maxWidth: WIN_W - PAD_H * 2 - 4, maxHeight: 170)
        let att = NSTextAttachment()
        att.image = th
        att.bounds = NSRect(x: 0, y: 0, width: th.size.width, height: th.size.height)
        c.run(NSAttributedString(attachment: att), after: 6)
        if r.shotPending {
            c.add("正在识别截图中的文字…", font: Theme.tiny, color: tertiary, after: 2, line: 3)
            return c.out
        }
        if r.query.isEmpty {
            c.add(r.shotError ?? "未识别到文字：图中可能没有文字，或图片过于模糊。",
                  font: Theme.tiny, color: tertiary, after: 2, line: 3)
            return c.out
        }
    }

    // ---- 头部：单词模式 vs 句子模式 ----
    let isSentence = wordCount(r.query) > 4 || r.query.count > 42

    // 缩写或无词典释义时，AI 解释才是主体，排到释义之前
    let aiFirst = !isSentence && (isAcronymQuery(r.query)
                                  || (r.local?.exists != true && !r.pending && r.translation == nil))

    func renderAI() {
        guard !r.aiDisabled else { return }
        if let ai = r.ai, !ai.isEmpty {
            c.add("AI 语境", font: Theme.section, color: accent, before: 10, after: 4, kern: 0.6)
            c.add(ai, font: Theme.aiBody, color: label, after: 4, line: 5.5)
        } else if r.aiLoading {
            c.add("AI 语境", font: Theme.section, color: accent, before: 10, after: 4, kern: 0.6)
            c.add("正在检索技术语境…", font: Theme.tiny, color: tertiary, after: 2, line: 3)
        } else if r.aiFailed {
            c.add("AI 语境", font: Theme.section, color: accent, before: 10, after: 4, kern: 0.6)
            c.add("获取失败，请检查 Key 或网络（菜单栏图标可重新设置）", font: Theme.tiny, color: tertiary, after: 2, line: 3)
        } else if !AIConfig.isConfigured, !r.pending {
            c.add("AI 语境", font: Theme.section, color: accent, before: 10, after: 4, kern: 0.6)
            c.add("未配置模型 —— 点菜单栏放大镜图标 →「设置 AI 模型…」", font: Theme.tiny, color: tertiary, after: 2, line: 3)
        }
    }

    if isSentence {
        // 句子模式：原文小字打底，译文大字做主
        let shown = r.query.count > 320 ? String(r.query.prefix(320)) + "…" : r.query
        c.add(shown, font: Theme.exEn, color: second, after: r.translation == nil ? 4 : 10, line: 3)
        if let tr = r.translation, !tr.isEmpty {
            c.add(tr, font: NSFont.systemFont(ofSize: 18, weight: .medium), color: label, after: 8, line: 4.5)
        } else if r.pending {
            c.add("翻译中…", font: Theme.tiny, color: tertiary, after: 4)
        }
    } else {
        var headword = r.query
        if let l = r.local, !l.word.isEmpty, !hasCJK(l.word) { headword = l.word }
        let titleFont = headword.count > 22
            ? NSFont.systemFont(ofSize: 18, weight: .semibold)
            : Theme.word
        c.add(headword, font: titleFont, color: label, after: 2, line: 0)

        let ipa = phoneticIPA(r)
        if !ipa.uk.isEmpty || !ipa.us.isEmpty {
            c.run(pronunciationLine(ipa, label: second, phon: second), after: 6, line: 2)
        }

        if r.pending {
            c.add("查询中…", font: Theme.tiny, color: tertiary, before: 6, after: 4)
        }
    }

    if aiFirst { renderAI() }

    // ---- 本地词典释义（主） ----
    if let l = r.local, !l.body.isEmpty {
        let body = beautifyBody(l.body)
        var lines = body.components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        // 缩写场景：只保留含该术语或标记为「缩」的义项，滤掉同形普通词（rag = 抹布）
        if isAcronymQuery(r.query) {
            let q = r.query.uppercased()
            lines = lines.filter { $0.contains(q) || $0.hasPrefix("缩") }
        }
        if !lines.isEmpty {
        c.add("释义", font: Theme.section, color: accent, before: 6, after: 3, kern: 0.6)
        let split = splitPOSPrefix(lines[0])
        if !split.pos.isEmpty {
            let posText = split.pos
            lines[0] = split.rest
            c.add(posText, font: Theme.pos, color: second, after: 3, line: 2)
            let rest = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.joined(separator: "\n")
            c.add(rest, font: Theme.body, color: label, after: 6, line: 4.5)
        } else {
            c.add(lines.joined(separator: "\n"), font: Theme.body, color: label, after: 6, line: 4.5)
        }
        }
    }

    // ---- AI 语境（非缩写场景放在释义之后） ----
    if !aiFirst { renderAI() }

    // ---- 百科定义（中文概念词，词典给不出时的主体内容） ----
    if let b = r.baike {
        c.add("百科定义", font: Theme.section, color: accent, before: 8, after: 3, kern: 0.6)
        if b.title != r.query, !b.title.isEmpty {
            c.add(b.title, font: Theme.pos, color: second, after: 2, line: 2)
        }
        c.add(b.summary, font: Theme.body, color: label, after: 3, line: 4.5)
        if !b.source.isEmpty {
            c.add("来源：\(b.source)", font: Theme.tiny, color: tertiary, after: 2, line: 2)
        }
    }

    // ---- 专业释义（有道 special） ----
    if let y = r.youdao, !y.specials.isEmpty, !isAcronymQuery(r.query) {
        c.add("专业释义", font: Theme.section, color: accent, before: 6, after: 3, kern: 0.6)
        for (major, terms) in y.specials.prefix(4) {
            let prefix = major.isEmpty ? "" : "【\(major)】"
            c.add(prefix + terms.joined(separator: " / "), font: Theme.body, color: label, after: 3, line: 3)
        }
    }

    // ---- 有道基本释义（本地词典缺位时） ----
    if let y = r.youdao, r.local?.exists != true, !y.trans.isEmpty {
        var entries = y.trans
        // 缩写场景：只保留术语义项（pos 标为「缩」或正文含该术语）
        if isAcronymQuery(r.query) {
            let q = r.query.uppercased()
            entries = entries.filter { $0.0.contains("缩") || $0.1.contains(q) }
        }
        if !entries.isEmpty {
        c.add("释义", font: Theme.section, color: accent, before: 6, after: 3, kern: 0.6)
        var grouped: [String: [String]] = [:]
        var order: [String] = []
        for (pos, body) in entries {
            let key = pos.isEmpty ? "释" : pos
            if grouped[key] == nil { grouped[key] = []; order.append(key) }
            grouped[key]?.append(body)
        }
        for key in order {
            let items = grouped[key] ?? []
            c.add(key + "  " + items.joined(separator: "；"), font: Theme.body, color: label, after: 3, line: 3)
        }
        }
    }

    // ---- 机器翻译（句子模式已在上方呈现） ----
    if !isSentence, let t = r.translation, !t.isEmpty {
        c.add(hasCJK(r.query) ? "英译" : "译文", font: Theme.section, color: accent, before: 6, after: 3, kern: 0.6)
        c.add(t, font: Theme.body, color: label, after: 4, line: 4)
    }

    // ---- 柯林斯 ----
    if let y = r.youdao, !y.collins.isEmpty, r.local?.exists != true, !isAcronymQuery(r.query) {
        c.add("柯林斯", font: Theme.section, color: accent, before: 8, after: 3, kern: 0.6)
        for item in y.collins.prefix(3) {
            var head = ""
            if !item.pos.isEmpty { head += item.pos }
            if !item.prof.isEmpty { head += "  ·\(item.prof)" }
            if !head.isEmpty { c.add(head, font: Theme.pos, color: second, after: 1, line: 2) }
            c.add(item.tran, font: Theme.exEn, color: label, after: 2, line: 3)
            if !item.exEn.isEmpty {
                c.add("· " + item.exEn, font: Theme.exEn, color: second, after: 1, line: 2)
                if !item.exCn.isEmpty {
                    c.add("  " + item.exCn, font: Theme.exCn, color: tertiary, after: 2, line: 2)
                }
            }
        }
    }

    // ---- 双语例句 ----
    if let y = r.youdao, !y.examples.isEmpty, r.local?.exists != true, !isAcronymQuery(r.query) {
        c.add("例句", font: Theme.section, color: accent, before: 8, after: 3, kern: 0.6)
        for (en, cn) in y.examples.prefix(3) {
            c.add("· " + en, font: Theme.exEn, color: label, after: 1, line: 2.5)
            c.add("  " + cn, font: Theme.exCn, color: second, after: 4, line: 2.5)
        }
    }

    // ---- 网络释义（缩写场景多为同形词，跳过） ----
    if let y = r.youdao, !y.webTrans.isEmpty, !isAcronymQuery(r.query) {
        c.add("网络释义", font: Theme.section, color: accent, before: 8, after: 3, kern: 0.6)
        var line = ""
        for (field, value) in y.webTrans.prefix(5) {
            let piece = field.isEmpty ? value : "\(value)（\(field)）"
            line += (line.isEmpty ? "" : "；") + piece
        }
        c.add(line, font: Theme.exCn, color: second, after: 3, line: 3)
    }

    // ---- 英英释义 ----
    if let y = r.youdao, !y.ee.isEmpty, r.local?.exists != true, !isAcronymQuery(r.query) {
        c.add("英英释义", font: Theme.section, color: accent, before: 8, after: 3, kern: 0.6)
        for line in y.ee.prefix(3) {
            c.add(line, font: Theme.tiny, color: second, after: 2, line: 2.5)
        }
    }

    // ---- 追问 ----
    if !r.asks.isEmpty {
        for (i, t) in r.asks.enumerated() {
            c.add(i == 0 ? "追问" : "追问 \(i + 1)",
                  font: Theme.section, color: accent, before: 12, after: 3, kern: 0.6)
            c.add("Q  " + t.question, font: Theme.bodyBold, color: label, after: 3, line: 3)
            if let a = t.answer, !a.isEmpty {
                c.add(a, font: Theme.aiBody, color: label, after: 3, line: 4.5)
            } else if t.loading {
                c.add(t.webUsed ? "联网检索并生成回答…" : "思考中…",
                      font: Theme.tiny, color: tertiary, after: 2, line: 3)
            } else if t.failed {
                c.add("没有拿到回答：检查模型 Key 或网络后重试", font: Theme.tiny, color: tertiary, after: 2, line: 3)
            }
            if t.webFailed {
                c.add("联网检索未取得有效结果，以下回答来自模型自身知识", font: Theme.tiny, color: tertiary, after: 2, line: 2)
            }
            if !t.sources.isEmpty {
                for (n, s) in t.sources.prefix(5).enumerated() {
                    let host = URL(string: s.1)?.host ?? s.1
                    c.add("[\(n + 1)] \(s.0)  ·\(host)", font: Theme.tiny, color: second, after: 1, line: 2)
                }
            }
        }
    }

    // ---- 空结果 ----
    if !r.pending {
        let hasAny = (r.local?.exists == true)
            || (r.youdao?.has == true)
            || (r.translation?.isEmpty == false)
            || (r.baike != nil)
        if !hasAny {
            c.add("没有找到词条", font: Theme.body, color: second, before: 8, after: 2)
            c.add("该词可能是专有名词或新造词，可换用更常见的写法再试。", font: Theme.tiny, color: tertiary, after: 2, line: 3)
        }
    }

    // ---- 页脚 ----
    var src: [String] = []
    if r.local?.exists == true { src.append("本地词典") }
    if r.youdao?.has == true { src.append("有道") }
    if r.translation != nil { src.append("MyMemory") }
    if let b = r.baike, !b.source.isEmpty { src.append(b.source) }
    if r.ai?.isEmpty == false {
        let m = AIConfig.model
        src.append(m.isEmpty ? "AI" : m)
    }
    let footer = "⌘C 复制 · Esc 关闭" + (src.isEmpty ? "" : "  ·  " + src.joined(separator: " / "))
    c.add(footer, font: Theme.tiny, color: tertiary, before: 14, after: 0, line: 2)

    return c.out
}

// MARK: - 发音
enum Accent {
    case uk, us, cn

    var title: String {
        switch self {
        case .uk: return "英"
        case .us: return "美"
        case .cn: return "读"
        }
    }
    var tip: String {
        switch self {
        case .uk: return "英式发音"
        case .us: return "美式发音"
        case .cn: return "朗读原文"
        }
    }
    var locale: String {
        switch self {
        case .uk: return "en-GB"
        case .us: return "en-US"
        case .cn: return "zh-CN"
        }
    }
    var key: String {
        switch self {
        case .uk: return "uk"
        case .us: return "us"
        case .cn: return "cn"
        }
    }
    var youdaoType: String {
        switch self {
        case .uk: return "1"
        case .us: return "2"
        case .cn: return "0"
        }
    }
}

/// 统一发音出口：优先用在线 TTS（音质好、区分英/美），失败或文本过长时回落到系统语音
final class Audio {
    static let shared = Audio()

    /// 在线 TTS 的文本上限，过长会被接口截断，改用系统语音
    static let remoteLimit = 220

    private let cache = NSCache<NSString, NSData>()
    /// 取流失败的键：下次点击直接走系统语音，不再等网络超时
    private let bad = NSCache<NSString, NSNumber>()
    private var player: AVAudioPlayer?
    private var playingFile: URL?
    private let synth = AVSpeechSynthesizer()

    private init() {
        cache.countLimit = 64
        bad.countLimit = 64
    }

    // MARK: 地址

    static func canRemote(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !t.isEmpty && !hasCJK(t) && t.count <= remoteLimit
    }

    static func url(_ text: String, _ accent: Accent) -> URL? {
        guard accent != .cn, canRemote(text) else { return nil }
        return URL(string: Net.build("https://dict.youdao.com/dictvoice",
                                     [("audio", text), ("type", accent.youdaoType)]))
    }

    /// 单词 / 短语 / 句子一视同仁，都能拿到英式与美式两个源
    static func urls(for text: String) -> (uk: URL, us: URL)? {
        guard let uk = url(text, .uk), let us = url(text, .us) else { return nil }
        return (uk, us)
    }

    private static func key(_ text: String, _ accent: Accent) -> NSString {
        "\(accent.locale)|\(text)" as NSString
    }

    /// 有道 TTS 有时对整句返回 500 JSON，靠 MP3 头校验挡掉
    private static func isAudio(_ d: Data?) -> Bool {
        guard let d = d, d.count > 1500 else { return false }
        let h = [UInt8](d.prefix(3))
        if h.count >= 3, h[0] == 0x49, h[1] == 0x44, h[2] == 0x33 { return true }  // "ID3"
        if let f = h.first, f == 0xFF { return true }                              // MPEG 帧同步
        return false
    }

    // MARK: 预取

    /// 结果一到就悄悄把音频拉下来，点击即刻出声
    func prefetch(_ text: String, _ accent: Accent) {
        guard let u = Audio.url(text, accent) else { return }
        let k = Audio.key(text, accent)
        if cache.object(forKey: k) != nil || bad.object(forKey: k) != nil { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let d = Net.get(u.absoluteString, timeout: 3)
            if let d = d, Audio.isAudio(d) {
                self.cache.setObject(d as NSData, forKey: k)
            } else {
                self.bad.setObject(1, forKey: k)
            }
        }
    }

    // MARK: 朗读

    func speak(_ raw: String, accent: Accent) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        dlog("speak [\(accent.title)] \(text.prefix(40))")

        // 中文内容不区分英美，统一走系统中文语音
        if accent == .cn || hasCJK(text) {
            speakLocal(text, .cn)
            return
        }

        let a: Accent = accent == .cn ? .us : accent
        guard let u = Audio.url(text, a) else {
            speakLocal(text, a)
            return
        }

        let k = Audio.key(text, a)
        if let d = cache.object(forKey: k) {
            play(d as Data)
            return
        }
        // 预取已判定失败 → 立刻系统语音，不给用户干等
        if bad.object(forKey: k) != nil {
            speakLocal(text, a)
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let d = Net.get(u.absoluteString, timeout: 3)
            if let d = d, Audio.isAudio(d) {
                self.cache.setObject(d as NSData, forKey: k)
                DispatchQueue.main.async { self.play(d) }
            } else {
                self.bad.setObject(1, forKey: k)
                DispatchQueue.main.async { self.speakLocal(text, a) }
            }
        }
    }

    private func play(_ data: Data) {
        synth.stopSpeaking(at: .immediate)
        player?.stop()
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("wl_\(UUID().uuidString).mp3")
        guard (try? data.write(to: tmp)) != nil else { return }
        if let old = playingFile { try? FileManager.default.removeItem(at: old) }
        playingFile = tmp
        player = try? AVAudioPlayer(contentsOf: tmp)
        player?.prepareToPlay()
        player?.play()
        dlog("audio: remote mp3 \(data.count)B playing=\(player?.isPlaying ?? false)")
    }

    private func speakLocal(_ text: String, _ accent: Accent) {
        player?.stop()
        synth.stopSpeaking(at: .immediate)
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: accent.locale)
        // 默认 0.5 偏快，略降一点便于听清连读
        u.rate = accent == .cn ? 0.48 : 0.46
        synth.speak(u)
        dlog("audio: system voice \(accent.locale) / \(u.voice?.name ?? "default")")
    }
}

// MARK: - 窗口
final class LookupWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) {
        // 正在追问输入框里打字时，Esc 只退出编辑，不关窗口
        if firstResponder is NSText || firstResponder is NSTextField {
            makeFirstResponder(nil)
            return
        }
        close()
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "r" {
            LookupController.shared.manualRefresh()
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "r" {
            LookupController.shared.manualRefresh()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - 追问输入条
/// 常驻在面板底部：输入问题回车发送，左侧地球按钮切换是否联网检索
final class AskBar: NSView {
    var onSend: ((String) -> Void)?
    var onToggleWeb: (() -> Void)?

    private(set) var webOn = false
    let field = NSTextField()
    private let sendBtn = NSButton()
    private let webBtn = NSButton()

    override var isFlipped: Bool { true }

    init(frame: NSRect, onSend: @escaping (String) -> Void) {
        super.init(frame: frame)
        self.onSend = onSend
        wantsLayer = true

        webBtn.bezelStyle = .inline
        webBtn.isBordered = false
        webBtn.image = NSImage(systemSymbolName: "globe", accessibilityDescription: "联网搜索")
        webBtn.imagePosition = .imageOnly
        webBtn.target = self
        webBtn.action = #selector(toggleWeb)
        webBtn.toolTip = "联网搜索（用必应检索后交给模型）"
        addSubview(webBtn)

        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: 12.5)
        field.placeholderString = "追问：换一种说法怎么讲？有来源吗？"
        field.target = self
        field.action = #selector(send)          // 回车即发送
        field.lineBreakMode = .byTruncatingTail
        addSubview(field)

        sendBtn.bezelStyle = .inline
        sendBtn.isBordered = false
        sendBtn.image = NSImage(systemSymbolName: "arrow.up.circle.fill", accessibilityDescription: "发送")
        sendBtn.imagePosition = .imageOnly
        sendBtn.target = self
        sendBtn.action = #selector(send)
        sendBtn.toolTip = "发送（回车）"
        addSubview(sendBtn)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let h = bounds.height
        let iy: CGFloat = 7
        webBtn.frame = NSRect(x: 6, y: (h - 22) / 2, width: 22, height: 22)
        sendBtn.frame = NSRect(x: bounds.width - 28, y: (h - 22) / 2, width: 22, height: 22)
        field.frame = NSRect(x: 32, y: iy - 1, width: bounds.width - 32 - 32, height: h - iy * 2 + 2)
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                               xRadius: 8, yRadius: 8)
        Palette.subtleFill.setFill()
        path.fill()
        Palette.border.setStroke()
        path.lineWidth = 0.5
        path.stroke()
    }

    func applyPalette() {
        field.textColor = Palette.primary
        field.placeholderString = "追问：换一种说法怎么讲？有来源吗？"
        webBtn.contentTintColor = webOn ? Palette.accent : Palette.secondary
        sendBtn.contentTintColor = Palette.secondary
        needsDisplay = true
    }

    func setWeb(_ on: Bool) {
        webOn = on
        applyPalette()
    }

    func clear() {
        field.stringValue = ""
    }

    @objc private func toggleWeb() {
        webOn.toggle()
        applyPalette()
        onToggleWeb?()
        window?.makeFirstResponder(field)
    }

    @objc private func send() {
        let t = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        field.stringValue = ""
        onSend?(t)
    }
}

final class LookupController: NSObject {
    static let shared = LookupController()

    private var window: LookupWindow?
    private var scroll: NSScrollView?
    private var text: NSTextView?
    private var speakerUK: NSButton?
    private var speakerUS: NSButton?
    private var speakerCN: NSButton?
    private var refreshBtn: NSButton?
    private var shotBtn: NSButton?
    private var askBar: AskBar?
    private var askStreamer: AIStreamer?
    private var generation = 0
    private var prefetchedQuery = ""
    /// 触发查词时前台 App 的 pid，用于面板激活期间回读它的选区
    private var sourcePID: pid_t?
    private var pollTimer: Timer?
    private var pollingInFlight = false
    private var candidate = ""
    private var candidateHits = 0
    private var lastResult: LookupResult?
    private var lastAttr: NSAttributedString?
    private var current: LookupResult?
    private var lastRefresh: CFTimeInterval = 0
    private var refreshScheduled = false
    private var contentW: CGFloat { WIN_W - PAD_H * 2 }

    private func ensureWindow() {
        if window != nil { return }
        let rect = NSRect(x: 0, y: 0, width: WIN_W, height: 480)
        let w = LookupWindow(contentRect: rect,
                             styleMask: [.titled, .closable, .fullSizeContentView],
                             backing: .buffered,
                             defer: false)
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isMovableByWindowBackground = true
        w.level = .floating
        w.backgroundColor = Palette.surface
        w.isOpaque = true
        w.hasShadow = true
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        w.standardWindowButton(.miniaturizeButton)?.isHidden = true
        w.standardWindowButton(.zoomButton)?.isHidden = true
        w.isReleasedWhenClosed = false

        let vis = NSView(frame: rect)
        vis.autoresizingMask = [.width, .height]
        vis.wantsLayer = true
        vis.layer?.cornerRadius = 12
        vis.layer?.masksToBounds = true
        w.contentView = vis

        let sv = NSScrollView(frame: NSRect(x: PAD_H, y: BOT_PAD + ASK_BAR_H + ASK_GAP,
                                            width: contentW,
                                            height: rect.height - TOP_PAD - BOT_PAD - ASK_BAR_H - ASK_GAP))
        sv.autoresizingMask = [.width, .height]
        sv.drawsBackground = false
        sv.hasVerticalScroller = true
        sv.scrollerStyle = .overlay
        sv.verticalScrollElasticity = .allowed
        sv.borderType = .noBorder
        vis.addSubview(sv)

        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: contentW, height: 100))
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: 0, height: 0)
        tv.textContainer?.lineFragmentPadding = 0
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.containerSize = NSSize(width: contentW, height: .greatestFiniteMagnitude)
        tv.textContainer?.lineBreakMode = .byWordWrapping
        tv.delegate = self
        // 行内发音按钮是链接，去掉系统默认的下划线与蓝色
        tv.linkTextAttributes = [
            .foregroundColor: Palette.secondary,
            .underlineStyle: 0,
            .cursor: NSCursor.pointingHand
        ]
        sv.documentView = tv

        // 角落按钮：仅在没有音标行时兜底（整句 / 中文），另加一个手动刷新
        let bw: CGFloat = 40, bh: CGFloat = 22, gap: CGFloat = 4
        let refreshW: CGFloat = 22
        let rightX = WIN_W - PAD_H - refreshW - gap

        func cornerButton(_ title: String, _ symbol: String, _ tip: String,
                          _ action: Selector, x: CGFloat, width: CGFloat) -> NSButton {
            let b = NSButton(frame: NSRect(x: x, y: rect.height - 30, width: width, height: bh))
            b.bezelStyle = .inline
            b.isBordered = false
            b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
            b.title = title
            b.imagePosition = title.isEmpty ? .imageOnly : .imageTrailing
            b.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
            b.contentTintColor = .secondaryLabelColor
            b.target = self
            b.action = action
            b.toolTip = tip
            b.autoresizingMask = [.minYMargin, .minXMargin]
            b.isHidden = true
            vis.addSubview(b)
            return b
        }

        speakerUS = cornerButton("美", "speaker.wave.2", "美式发音", #selector(playUS),
                                 x: rightX - bw, width: bw)
        speakerUK = cornerButton("英", "speaker.wave.2", "英式发音", #selector(playUK),
                                 x: rightX - bw * 2 - gap, width: bw)
        speakerCN = cornerButton("读", "speaker.wave.2", "朗读原文", #selector(playCN),
                                 x: rightX - bw, width: bw)
        refreshBtn = cornerButton("", "arrow.clockwise", "重新读取选中内容（⌘R）",
                                  #selector(manualRefresh),
                                  x: WIN_W - PAD_H - refreshW, width: refreshW)
        // 截图取词：无法用选区取到文本（图片 / 自绘界面 / 视频画面）时用
        shotBtn = cornerButton("", "camera.viewfinder", "截图识别（⌥⌘S）",
                               #selector(takeScreenshot), x: PAD_H, width: 22)
        shotBtn?.isHidden = false

        // 底部追问条
        let ab = AskBar(frame: NSRect(x: PAD_H, y: BOT_PAD, width: contentW, height: ASK_BAR_H)) {
            [weak self] q in self?.submitAsk(q)
        }
        ab.autoresizingMask = [.width, .maxYMargin]
        vis.addSubview(ab)
        askBar = ab

        window = w
        scroll = sv
        text = tv
    }

    func show(query rawQuery: String, activate: Bool = true, shot: NSImage? = nil) {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        generation += 1
        let gen = generation
        ensureWindow()
        guard let w = window, text != nil else { return }

        // 记下来源 App：面板激活期间要回读它的选区实现自动刷新
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        if front != Selection.selfPid { sourcePID = front }

        applyPalette()
        hideCornerButtons()
        refreshBtn?.isHidden = false
        candidate = ""
        candidateHits = 0
        // 换词条即结束上一轮的追问
        askStreamer?.cancel()
        askStreamer = nil
        askBar?.clear()
        dlog("show window for: \(query.prefix(60)) shot=\(shot != nil)")

        var seed = LookupResult(query: query)
        seed.shot = shot
        seed.pending = !query.isEmpty
        seed.aiLoading = AIConfig.isConfigured && !query.isEmpty
        seed.aiDisabled = query.isEmpty
        current = seed
        lastRefresh = 0
        setContent(buildContent(seed), resize: true)
        positionWindow()
        if activate {
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
        } else if !w.isVisible {
            w.orderFront(nil)
        }
        dlog("after orderFront: visible=\(w.isVisible) frame=\(w.frame) alpha=\(w.alphaValue) screen=\(String(describing: w.screen?.frame))")

        // 截图里没识别到文字：只展示截图与说明，不查词典
        guard !query.isEmpty else {
            stopPolling()
            return
        }

        // 词典链路
        Engine.run(query: query) { [weak self] result in
            guard let self = self, self.generation == gen else { return }
            var merged = result
            merged.ai = self.current?.ai
            merged.aiLoading = self.current?.aiLoading ?? false
            merged.aiFailed = self.current?.aiFailed ?? false
            // 追问记录与截图来源挂在 current 上，不能被词典结果的覆盖清空
            merged.asks = self.current?.asks ?? []
            merged.shot = self.current?.shot
            self.current = merged
            self.refresh(force: !result.pending)
        }

        // AI 链路（并行，流式）
        if AIConfig.isConfigured {
            AIExplain.shared.ask(query) { [weak self] partial in
                guard let self = self, self.generation == gen else { return }
                self.current?.ai = partial
                self.current?.aiLoading = true
                self.refresh()
            } onDone: { [weak self] text in
                guard let self = self, self.generation == gen else { return }
                self.current?.aiLoading = false
                if let t = text, !t.isEmpty {
                    self.current?.ai = t
                } else {
                    self.current?.ai = nil
                    self.current?.aiFailed = true
                }
                self.refresh(force: true)
            }
        } else {
            AIExplain.shared.cancel()
        }

        // 面板可见期间持续跟随选区变化；截图结果不跟，免得旧选区文本把识别结果冲掉
        if shot == nil { startPolling() } else { stopPolling() }
    }

    // MARK: - 截图识别

    @objc private func takeScreenshot() { startScreenshot() }

    /// 截图取词入口（菜单 / ⌥⌘S / 面板左上相机）：交互式框选 → 识别 → 查词
    func startScreenshot() {
        Screenshot.captureInteractive { [weak self] img in
            guard let img = img else { return }
            self?.showScreenshot(img)
        }
    }

    /// 截图 → 多模态模型 OCR（失败/无 Key 兜底本地 Vision OCR）→ 识别文字走正常查词
    func showScreenshot(_ image: NSImage) {
        guard let png = image.pngData() else { return }
        ensureWindow()
        generation += 1
        let gen = generation
        applyPalette()
        hideCornerButtons()
        refreshBtn?.isHidden = false
        candidate = ""
        candidateHits = 0
        askStreamer?.cancel()
        askStreamer = nil
        askBar?.clear()
        var seed = LookupResult(query: "")
        seed.shot = image
        seed.shotPending = true
        seed.pending = false
        seed.aiDisabled = true
        current = seed
        lastRefresh = 0
        setContent(buildContent(seed), resize: true)
        positionWindow()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        stopPolling()
        dlog("screenshot captured: \(Int(image.size.width))x\(Int(image.size.height))")

        if AIConfig.isConfigured {
            AIVision.recognize(png) { [weak self] text, err in
                DispatchQueue.main.async {
                    guard let self = self, self.generation == gen else { return }
                    if let t = text.map(normalizeShotText), !t.isEmpty {
                        dlog("shot OCR: model \(t.count) chars")
                        self.show(query: String(t.prefix(1200)), activate: false, shot: image)
                    } else {
                        dlog("shot OCR: model empty err=\(err ?? "nil") → local Vision")
                        self.localOCRShot(image: image, gen: gen, modelErr: err)
                    }
                }
            }
        } else {
            localOCRShot(image: image, gen: gen, modelErr: "未配置模型")
        }
    }

    /// 本地 Vision OCR 兜底（多模态模型不可用 / 无 Key 时）
    private func localOCRShot(image: NSImage, gen: Int, modelErr: String?) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let local = VisionOCR.recognize(image)
            DispatchQueue.main.async {
                guard let self = self, self.generation == gen else { return }
                let t = normalizeShotText(local)
                if !t.isEmpty {
                    dlog("shot OCR: local \(t.count) chars")
                    self.show(query: String(t.prefix(1200)), activate: false, shot: image)
                } else {
                    self.current?.shotPending = false
                    self.current?.shotError = modelErr.map { "未识别到文字（\($0)）" }
                        ?? "未识别到文字：图中可能没有文字，或图片过于模糊"
                    self.refresh(force: true)
                    dlog("shot OCR failed: no text anywhere")
                }
            }
        }
    }

    /// 流式输出时限流刷新，避免每个 token 都重排
    private func refresh(force: Bool = false) {
        guard let r = current else { return }
        let now = CACurrentMediaTime()
        if !force, now - lastRefresh < 0.06 {
            if refreshScheduled { return }
            refreshScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                self?.refreshScheduled = false
                self?.refresh(force: true)
            }
            return
        }
        lastRefresh = now
        lastResult = r
        setContent(buildContent(r), resize: true)
        updateCornerButtons()
        prefetchAudio(r.query)
    }

    /// 按当前生效外观刷新窗口底色、边框与控件
    private func applyPalette() {
        guard let w = window else { return }
        w.appearance = Palette.appearance
        w.backgroundColor = Palette.surface
        if let cv = w.contentView {
            cv.layer?.backgroundColor = Palette.surface.cgColor
            cv.layer?.borderWidth = 0.5
            cv.layer?.borderColor = Palette.border.cgColor
        }
        scroll?.backgroundColor = Palette.surface
        text?.backgroundColor = Palette.surface
        text?.insertionPointColor = Palette.primary
        text?.linkTextAttributes = [
            .foregroundColor: Palette.secondary,
            .underlineStyle: 0,
            .cursor: NSCursor.pointingHand
        ]
        for b in [speakerUK, speakerUS, speakerCN, refreshBtn, shotBtn] {
            b?.contentTintColor = Palette.secondary
        }
        askBar?.applyPalette()
        w.invalidateShadow()
    }

    /// 外观切换：底色与已渲染的文字一起重建，避免白底深字/黑底浅字错配
    func restyle() {
        applyPalette()
        if let r = lastResult {
            setContent(buildContent(r), resize: true)
        }
    }

    private func setContent(_ attr: NSAttributedString, resize: Bool) {
        guard let tv = text else { return }
        lastAttr = attr
        tv.textStorage?.setAttributedString(attr)
        // 清掉遗留选区，避免整行被高亮
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        if resize {
            fitHeight()
            // 新内容从顶部开始看，避免沿用上一次的滚动位置把标题截掉
            if let sv = scroll, let clip = sv.contentView as? NSClipView {
                clip.scroll(to: NSPoint(x: 0, y: 0))
                sv.reflectScrolledClipView(clip)
            }
        }
    }

    /// 用独立的排版引擎测量高度，避免依赖 NSTextView 的异步布局状态
    private func measuredHeight(_ attr: NSAttributedString) -> CGFloat {
        let storage = NSTextStorage(attributedString: attr)
        let lm = NSLayoutManager()
        let tc = NSTextContainer(size: NSSize(width: contentW, height: .greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        tc.lineBreakMode = .byWordWrapping
        lm.addTextContainer(tc)
        storage.addLayoutManager(lm)
        lm.ensureLayout(for: tc)
        return lm.usedRect(for: tc).height
    }

    private func fitHeight() {
        guard let w = window, let attr = lastAttr else { return }
        let h = measuredHeight(attr)
        let desired = min(max(h.rounded(.up) + TOP_PAD + BOT_PAD + ASK_BAR_H + ASK_GAP + 8, 210), 680)
        var f = w.frame
        let top = f.maxY
        f.size.height = desired
        f.origin.y = top - desired
        if let sf = w.screen?.visibleFrame {
            if f.minY < sf.minY + 12 { f.origin.y = sf.minY + 12 }
            if f.maxY > sf.maxY - 12 { f.origin.y = sf.maxY - 12 - desired }
        }
        w.setFrame(f, display: true, animate: false)
        scroll?.frame = NSRect(x: PAD_H, y: BOT_PAD + ASK_BAR_H + ASK_GAP,
                               width: contentW,
                               height: f.height - TOP_PAD - BOT_PAD - ASK_BAR_H - ASK_GAP)
        askBar?.frame = NSRect(x: PAD_H, y: BOT_PAD, width: contentW, height: ASK_BAR_H)
        let bw: CGFloat = 40, gap: CGFloat = 4, refreshW: CGFloat = 22
        let by = f.height - 30
        let rightX = WIN_W - PAD_H - refreshW - gap
        speakerUS?.frame.origin = NSPoint(x: rightX - bw, y: by)
        speakerUK?.frame.origin = NSPoint(x: rightX - bw * 2 - gap, y: by)
        speakerCN?.frame.origin = NSPoint(x: rightX - bw, y: by)
        refreshBtn?.frame.origin = NSPoint(x: WIN_W - PAD_H - refreshW, y: by)
        shotBtn?.frame.origin = NSPoint(x: PAD_H, y: by)
    }

    private func positionWindow() {
        guard let w = window else { return }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main
        guard let sf = screen?.visibleFrame else { return }
        var f = w.frame
        f.origin.x = sf.midX - f.width / 2
        // 按当前内容高度定位在屏幕上部；内容变长时 fitHeight 会自动向上让位
        f.origin.y = sf.maxY - f.height - sf.height * 0.13
        if f.origin.y < sf.minY { f.origin.y = sf.minY + 20 }
        w.setFrame(f, display: false)
        dlog("positionWindow -> \(f), visibleFrame=\(sf)")
    }

    // MARK: - 追问

    /// 调试入口：命令行直接把问题喂进来
    func debugSubmitAsk(_ q: String, web: Bool) {
        askBar?.setWeb(web)
        askBar?.field.stringValue = q
        submitAsk(q)
    }

    /// 调试入口：把焦点放到追问输入框，模拟用户直接打字
    func debugFocusAsk() {
        guard let w = window, let f = askBar?.field else { return }
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(f)
    }

    /// 针对当前划线内容追问：可选先联网检索，再把摘要和问题一起交给模型
    private func submitAsk(_ question: String) {
        guard let base = lastResult ?? current else { return }
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        askBar?.clear()
        guard AIConfig.isConfigured else {
            current?.asks.append(AskTurn(question: q, answer: nil, loading: false, failed: true))
            refresh(force: true)
            return
        }

        var turn = AskTurn()
        turn.question = q
        turn.loading = true
        turn.webUsed = askBar?.webOn ?? false
        current?.asks.append(turn)
        let idx = (current?.asks.count ?? 1) - 1
        refresh(force: true)
        scrollToBottom()

        let useWeb = turn.webUsed
        let scope = base.query
        let dict = base.local?.body
        let ai = base.ai
        let gen = generation
        // 截图来源的结果：追问把原图一起给视觉模型
        let shotPNG = base.shot?.pngData()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var hits: [WebSearch.Hit] = []
            if useWeb {
                // 带上划线内容做上下文，问题本身太长会稀释检索词，截一段即可
                let kw = scope.count > 60 ? String(scope.prefix(60)) : scope
                let tail = q.count > 30 ? String(q.prefix(30)) : q
                hits = WebSearch.search("\(kw) \(tail)", limit: 5)
                dlog("ask web search: \(hits.count) hits for \(kw.prefix(24)) / \(q.prefix(24))")
            }
            let msgs: [[String: Any]]
            let model: String
            if let png = shotPNG {
                msgs = AIPrompt.askMessagesWithImage(query: scope, dict: dict, ai: ai,
                                                     question: q, hits: hits, imagePNG: png)
                model = AIConfig.visionModel
            } else {
                msgs = AIPrompt.askMessages(query: scope, dict: dict, ai: ai,
                                            question: q, hits: hits)
                model = AIConfig.model
            }
            DispatchQueue.main.async {
                guard let self = self, self.generation == gen else { return }
                if let c = self.current, idx < c.asks.count {
                    self.current?.asks[idx].sources = hits.map { ($0.title, $0.link) }
                    self.current?.asks[idx].webUsed = useWeb && !hits.isEmpty
                    self.current?.asks[idx].webFailed = useWeb && hits.isEmpty
                }
                self.refresh(force: true)

                let s = AIStreamer()
                self.askStreamer = s
                s.onDelta = { [weak self] partial in
                    guard let self = self, self.generation == gen else { return }
                    self.current?.asks[idx].answer = partial
                    self.refresh()
                }
                s.onDone = { [weak self] text in
                    guard let self = self, self.generation == gen else { return }
                    self.askStreamer = nil
                    guard let c = self.current, idx < c.asks.count else { return }
                    self.current?.asks[idx].loading = false
                    if let t = text, !t.isEmpty {
                        self.current?.asks[idx].answer = t
                        dlog("ask done: \(t.count) chars")
                    } else {
                        self.current?.asks[idx].failed = true
                        dlog("ask failed (no content)")
                    }
                    self.refresh(force: true)
                    self.scrollToBottom()
                }
                dlog("ask stream: model=\(model) withImage=\(shotPNG != nil)")
                s.start(messages: msgs, maxTokens: 900, temperature: 0.4, model: model)
            }
        }
    }

    /// 追问回答在正文末尾，提交后把视图滚到底，免得用户以为没反应
    private func scrollToBottom() {
        // 排版高度是异步算出来的，先同步一次，再等一拍兜底
        for delay in [0.0, 0.12] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let tv = self?.text, let sv = self?.scroll,
                      let st = tv.textStorage, st.length > 0 else { return }
                tv.layoutManager?.ensureLayout(for: tv.textContainer!)
                let maxY = max(0, tv.frame.height - sv.contentView.bounds.height)
                sv.contentView.scroll(to: NSPoint(x: 0, y: maxY))
                sv.reflectScrolledClipView(sv.contentView)
                tv.scrollRangeToVisible(NSRange(location: st.length, length: 0))
            }
        }
    }

    // MARK: - 发音

    private func hideCornerButtons() {
        for b in [speakerUK, speakerUS, speakerCN] { b?.isHidden = true }
    }

    /// 有音标行时发音按钮已在行内，角落按钮不再出现；
    /// 整句 / 中文没有音标行，才用角落按钮兜底
    private func updateCornerButtons() {
        guard let r = lastResult else { hideCornerButtons(); return }
        let text = r.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { hideCornerButtons(); return }

        let ipa = phoneticIPA(r)
        let hasPhonLine = !ipa.uk.isEmpty || !ipa.us.isEmpty
        let isCN = hasCJK(text)
        speakerUK?.isHidden = hasPhonLine || isCN
        speakerUS?.isHidden = hasPhonLine || isCN
        speakerCN?.isHidden = hasPhonLine || !isCN
        refreshBtn?.isHidden = false
    }

    /// 结果就绪即预取两版音频，点击零等待
    private func prefetchAudio(_ query: String) {
        guard prefetchedQuery != query else { return }
        prefetchedQuery = query
        guard Audio.canRemote(query) else { return }
        Audio.shared.prefetch(query, .uk)
        Audio.shared.prefetch(query, .us)
    }

    @objc private func playUK() { speak(.uk) }
    @objc private func playUS() { speak(.us) }
    @objc private func playCN() { speak(.cn) }

    private func speak(_ accent: Accent) {
        guard let q = lastResult?.query else { return }
        Audio.shared.speak(q, accent: accent)
    }

    // MARK: - 跟随选区自动刷新 / 手动刷新

    @objc func manualRefresh() {
        let currentQuery = current?.query ?? lastResult?.query ?? ""
        let pid = sourcePID
        // 读选区可能等 AX 超时，放后台，窗口不卡
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let t = Selection.readFocused(fallback: pid)
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let t = t, !t.isEmpty, t != currentQuery {
                    dlog("manual refresh: \(t.prefix(40))")
                    self.show(query: t, activate: false)
                } else if !currentQuery.isEmpty {
                    dlog("manual refresh: re-run \(currentQuery.prefix(40))")
                    self.show(query: currentQuery, activate: false)
                }
            }
        }
    }

    private func startPolling() {
        pollTimer?.invalidate()
        let t = Timer(timeInterval: 0.7, repeats: true) { [weak self] _ in self?.pollSelection() }
        t.tolerance = 0.15
        RunLoop.main.add(t, forMode: .common)
        pollTimer = t
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// 面板可见期间轮询来源 App 的选区：连续两次读到同一段新文本才切换，
    /// 避免拖动选择过程中反复闪。AX 读取放后台，避免阻塞主线程让窗口点不动
    private func pollSelection() {
        guard let w = window, w.isVisible else { stopPolling(); return }
        guard !pollingInFlight else { return }
        pollingInFlight = true
        let pid = sourcePID
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let t = Selection.readFocused(fallback: pid)
            DispatchQueue.main.async {
                self?.pollingInFlight = false
                self?.applyPolled(t)
            }
        }
    }

    private func applyPolled(_ raw: String?) {
        // 截图识别结果不跟随选区刷新，免得旧选区文本把识别结果冲掉
        if current?.shot != nil { return }
        guard let raw = raw else {
            candidate = ""
            candidateHits = 0
            return
        }
        let text = String(raw.prefix(1200))
        guard text != current?.query else { return }
        if text != candidate {
            candidate = text
            candidateHits = 1
            return
        }
        candidateHits += 1
        guard candidateHits >= 2 else { return }
        candidateHits = 0
        dlog("poll: selection -> \(text.prefix(40))")
        show(query: text, activate: false)
    }
}

extension LookupController: NSTextViewDelegate {
    /// 行内「英 / 美」发音按钮是链接，点它出声
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let raw = (link as? URL)?.absoluteString ?? (link as? String ?? "")
        guard raw.hasPrefix("\(SAY_SCHEME)://") else { return false }
        switch raw.replacingOccurrences(of: "\(SAY_SCHEME)://", with: "") {
        case "uk": speak(.uk)
        case "us": speak(.us)
        case "cn": speak(.cn)
        default: return false
        }
        return true
    }
}

// MARK: - 读取其他 App 中选中的文本
enum Selection {
    static var axTrusted: Bool { AXIsProcessTrusted() }

    /// 触发系统自带的授权引导，把本 App 加入辅助功能列表
    static func requestAX() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    static func read() -> String? {
        if let t = viaAX() { return t }
        return viaCopy()
    }

    static var selfPid: pid_t { ProcessInfo.processInfo.processIdentifier }

    /// 读指定 App 当前选中文本，只走 AX、不碰剪贴板，可安全高频轮询
    static func axText(in pid: pid_t) -> String? {
        guard pid > 0, pid != selfPid else { return nil }
        let app = AXUIElementCreateApplication(pid)
        // 目标 App 卡住时 AX 调用会拖很久，卡住主线程 → 必须设短超时
        AXUIElementSetMessagingTimeout(app, 1.0)
        var focused: AnyObject?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let el = focused, CFGetTypeID(el) == AXUIElementGetTypeID() else { return nil }
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(el as! AXUIElement,
                                           kAXSelectedTextAttribute as CFString, &value) == .success,
              let raw = value as? String else { return nil }
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// 面板激活期间取选区：前台不是本 App 就读前台，否则回落到触发时的来源 App
    static func readFocused(fallback pid: pid_t?) -> String? {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        if front != selfPid, let t = axText(in: front) { return t }
        if let p = pid, p != selfPid, let t = axText(in: p) { return t }
        return nil
    }

    /// 优先走辅助功能接口，无副作用、不碰剪贴板
    private static func viaAX() -> String? {
        let system = AXUIElementCreateSystemWide()
        var focused: AnyObject?
        let fErr = AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused)
        guard fErr == .success, let el = focused, CFGetTypeID(el) == AXUIElementGetTypeID() else {
            dlog("AX focusedElement failed, code=\(fErr.rawValue)")
            return nil
        }
        var value: AnyObject?
        let err = AXUIElementCopyAttributeValue(el as! AXUIElement, kAXSelectedTextAttribute as CFString, &value)
        guard err == .success, let raw = value as? String else {
            dlog("AX selectedText failed, code=\(err.rawValue)")
            return nil
        }
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// 兜底：模拟 ⌘C，读剪贴板后立即还原
    private static func viaCopy() -> String? {
        let pb = NSPasteboard.general
        let before = pb.changeCount
        let saved = pb.pasteboardItems?.compactMap { item -> [NSPasteboard.PasteboardType: Data]? in
            var d: [NSPasteboard.PasteboardType: Data] = [:]
            for ty in item.types { if let data = item.data(forType: ty) { d[ty] = data } }
            return d.isEmpty ? nil : d
        }

        postCommandC()

        var waited = 0
        while pb.changeCount == before && waited < 30 {
            usleep(20_000)
            waited += 1
        }
        let text = pb.string(forType: .string)

        if let saved = saved, pb.changeCount != before {
            pb.clearContents()
            pb.writeObjects(saved.map { dict in
                let item = NSPasteboardItem()
                for (k, v) in dict { item.setData(v, forType: k) }
                return item
            })
        }

        guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    private static func postCommandC() {
        let src = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: 0x08, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: 0x08, keyDown: false) else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        usleep(15_000)
        up.post(tap: .cghidEventTap)
    }
}

// MARK: - 全局热键
final class HotKey {
    static let shared = HotKey()
    private var ref: EventHotKeyRef?
    private var refShot: EventHotKeyRef?
    var onTrigger: (() -> Void)?
    var onShot: (() -> Void)?

    @discardableResult
    func install() -> Bool {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        let handler: EventHandlerUPP = { _, event, _ in
            var hk = EventHotKeyID(signature: OSType(0x574C4B50), id: 0)
            if let e = event {
                GetEventParameter(e, EventParamName(kEventParamDirectObject),
                                  EventParamType(typeEventHotKeyID), nil,
                                  MemoryLayout<EventHotKeyID>.size, nil, &hk)
            }
            DispatchQueue.main.async {
                if hk.id == 2 { HotKey.shared.onShot?() } else { HotKey.shared.onTrigger?() }
            }
            return noErr
        }
        InstallEventHandler(GetApplicationEventTarget(), handler, 1, &spec, nil, nil)

        let idD = EventHotKeyID(signature: OSType(0x574C4B50), id: 1)   // 'WLKP' 查词
        let stD = RegisterEventHotKey(UInt32(kVK_ANSI_D), UInt32(cmdKey | optionKey),
                                      idD, GetApplicationEventTarget(), 0, &ref)
        let idS = EventHotKeyID(signature: OSType(0x574C4B50), id: 2)   // 截图识别
        let stS = RegisterEventHotKey(UInt32(kVK_ANSI_S), UInt32(cmdKey | optionKey),
                                      idS, GetApplicationEventTarget(), 0, &refShot)
        dlog("hotkey ⌥⌘D status=\(stD)  ⌥⌘S status=\(stS)")
        return stD == noErr
    }
}

// MARK: - 连接自检
func aiTestConnection(key overrideKey: String? = nil,
                      timeout: TimeInterval = 20,
                      completion: @escaping (String) -> Void) {
    // 传 overrideKey 时用「候选密钥」（验证通过才写钥匙串）；不传则用已保存的
    guard let key = (overrideKey ?? AIConfig.apiKey), !key.isEmpty else {
        completion("未填写 Key"); return
    }
    guard !AIConfig.baseURL.isEmpty else { completion("未填写接口地址"); return }
    guard !AIConfig.model.isEmpty else { completion("未填写模型名称"); return }
    guard let url = URL(string: AIConfig.baseURL + "/chat/completions") else {
        completion("接口地址格式错误"); return
    }
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.timeoutInterval = timeout
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    let body: [String: Any] = [
        "model": AIConfig.model,
        "messages": [["role": "user", "content": "ping"]],
        "max_tokens": 8,
        "stream": false
    ]
    req.httpBody = try? JSONSerialization.data(withJSONObject: body)

    URLSession.shared.dataTask(with: req) { data, resp, err in
        var msg = ""
        if let e = err {
            msg = "网络错误：\(e.localizedDescription)"
        } else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let raw = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            if code == 200 {
                msg = "连接成功（HTTP 200）"
            } else if code == 401 || code == 403 {
                msg = "密钥无效或已过期（HTTP \(code)）"
            } else if code == 404 {
                msg = "地址或模型名不对（HTTP 404）：\(raw.prefix(120))"
            } else {
                msg = "HTTP \(code)：\(raw.prefix(140))"
            }
        }
        dlog("AI selftest: \(msg)")
        // 不做线程判定：由调用方决定是否切回主线程
        completion(msg)
    }.resume()
}

// MARK: - AI 配置面板（真窗口，避免 NSAlert 附带视图取值异常）
final class AIConfigWindow: NSObject, NSWindowDelegate {
    static let shared = AIConfigWindow()

    private var win: NSWindow?
    private var fBase: NSTextField!
    private var fModel: NSTextField!
    private var fVision: NSTextField!
    private var fImage: NSTextField!
    private var fVideo: NSTextField!
    private var fKey: NSTextField!

    /// 仅调试自检用：取 API Key 框当前内容
    var debugKeyText: String { fKey?.stringValue ?? "" }
    private var statusLabel: NSTextField!

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        if let w = win {
            fill()
            w.makeKeyAndOrderFront(nil)
            return
        }

        let W: CGFloat = 470, H: CGFloat = 380
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: W, height: H),
                         styleMask: [.titled, .closable],
                         backing: .buffered, defer: false)
        w.title = "AI 模型配置"
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        w.level = .floating

        let cv = NSView(frame: NSRect(x: 0, y: 0, width: W, height: H))
        w.contentView = cv

        let hint = NSTextField(wrappingLabelWithString:
            "填写任意 OpenAI 兼容服务的接口地址、模型名与 API Key。\n接口地址填到 /v1 为止，工具会自动拼 /chat/completions。\n截图识别与带图追问走「视觉模型」，留空则沿用主模型。\n图像 / 视频模型为可选项，用于生图改图与生成视频，共用同一 Key。")
        hint.frame = NSRect(x: 20, y: H - 80, width: W - 40, height: 70)
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        cv.addSubview(hint)

        func field(_ y: CGFloat, _ title: String, _ ph: String,
                   mono: Bool = false, secure: Bool = false) -> NSTextField {
            let lb = NSTextField(labelWithString: title)
            lb.frame = NSRect(x: 20, y: y + 4, width: 66, height: 17)
            lb.font = .systemFont(ofSize: 11)
            lb.textColor = .secondaryLabelColor
            let box = NSRect(x: 90, y: y, width: W - 110, height: 24)
            let tf: NSTextField = secure ? NSSecureTextField(frame: box) : NSTextField(frame: box)
            tf.placeholderString = ph
            tf.isEditable = true
            tf.isSelectable = true
            tf.isBezeled = true
            tf.bezelStyle = .roundedBezel
            tf.font = mono ? NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
                           : NSFont.systemFont(ofSize: 12)
            cv.addSubview(lb)
            cv.addSubview(tf)
            return tf
        }

        fBase = field(H - 104, "接口地址", "https://your-endpoint.example/v1", mono: true)
        fModel = field(H - 138, "模型", "模型名称，如 gpt-4o-mini / deepseek-chat", mono: true)
        fVision = field(H - 172, "视觉模型", "留空 = 沿用主模型（需支持图片输入）", mono: true)
        fImage = field(H - 206, "图像模型", "可选：图像生成 / 编辑模型（/images/generations）", mono: true)
        fVideo = field(H - 240, "视频模型", "可选：视频生成模型（/videos）", mono: true)
        // 密码框：输入回显圆点；已保存的 Key 不回填任何明文
        fKey = field(H - 274, "API Key", "粘贴 API Key", mono: true, secure: true)

        statusLabel = NSTextField(wrappingLabelWithString: "")
        statusLabel.frame = NSRect(x: 20, y: 44, width: W - 140, height: 32)
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        cv.addSubview(statusLabel)

        func button(_ title: String, _ x: CGFloat, _ wid: CGFloat, _ action: Selector) {
            let b = NSButton(title: title, target: self, action: action)
            b.frame = NSRect(x: x, y: 12, width: wid, height: 28)
            b.bezelStyle = .rounded
            if title == "保存" { b.keyEquivalent = "\r" }
            cv.addSubview(b)
        }
        button("取消", W - 78 - 84 - 84, 78, #selector(cancel))
        button("测试连接", W - 78 - 84, 84, #selector(test))
        button("保存", W - 78, 70, #selector(save))

        win = w
        fill()
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(fKey)
    }

    private func fill() {
        let o = AIConfig.load()
        fBase.stringValue = (o["baseURL"] as? String) ?? AIConfig.baseURL
        fModel.stringValue = (o["model"] as? String) ?? AIConfig.model
        fVision.stringValue = (o["visionModel"] as? String) ?? ""
        fImage.stringValue = (o["imageModel"] as? String) ?? ""
        fVideo.stringValue = (o["videoModel"] as? String) ?? ""
        // 密码框永不回填明文：留空 = 沿用已存 Key；已存时只在占位符露末 4 位
        fKey.stringValue = ""
        if AIConfig.hasKey {
            fKey.placeholderString = "已保存 \(AIConfig.maskedKey)，留空不改"
            statusLabel.stringValue = "Key 已加密存于钥匙串 \(AIConfig.maskedKey)"
        } else {
            fKey.placeholderString = "粘贴 API Key"
            statusLabel.stringValue = "当前未配置 Key"
        }
    }

    @objc private func save() {
        let typed = fKey.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = fBase.stringValue, m = fModel.stringValue
        // 输入框留空 = 不改已保存的 Key
        let candidate = typed.isEmpty ? (AIConfig.apiKey ?? "") : typed

        AIConfig.save(base: b, model: m, vision: fVision.stringValue,
                      image: fImage.stringValue, video: fVideo.stringValue)   // 端点/模型先落盘，不碰密钥
        AICache.clear()
        dlog("AI config: base=\(AIConfig.baseURL) model=\(AIConfig.model) vision=\(AIConfig.visionModel) image=\(AIConfig.imageModel) video=\(AIConfig.videoModel) candidateLen=\(candidate.count)")

        guard !candidate.isEmpty else {
            statusLabel.stringValue = "Key 为空：填入后再保存"
            return
        }
        statusLabel.stringValue = "正在验证连接…"
        aiTestConnection(key: candidate) { [weak self] msg in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard msg.contains("成功") else {
                    self.statusLabel.stringValue = "Key 未保存（验证未通过）：" + msg
                    return
                }
                // 连接成功才把 Key 写进钥匙串（系统加密），并清掉输入框明文
                if AIConfig.setKey(candidate) {
                    self.fKey.stringValue = ""
                    self.fill()
                    self.statusLabel.stringValue = "已保存 · Key 已加密存入钥匙串"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { self.win?.close() }
                } else {
                    self.statusLabel.stringValue = "连接正常，但钥匙串写入失败，请重试"
                }
            }
        }
    }

    @objc private func test() {
        let typed = fKey.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = typed.isEmpty ? (AIConfig.apiKey ?? "") : typed
        // 测试用候选 Key，不写钥匙串；端点/模型可先落盘（不含密钥）
        AIConfig.save(base: fBase.stringValue, model: fModel.stringValue, vision: fVision.stringValue,
                      image: fImage.stringValue, video: fVideo.stringValue)
        guard !candidate.isEmpty else { statusLabel.stringValue = "Key 为空"; return }
        statusLabel.stringValue = "正在连接 \(AIConfig.baseURL) …"
        aiTestConnection(key: candidate) { [weak self] msg in
            DispatchQueue.main.async {
                self?.statusLabel.stringValue = msg.contains("成功")
                    ? "连接正常 · 点「保存」写入钥匙串"
                    : msg
            }
        }
    }

    @objc private func cancel() { win?.close() }
}

// MARK: - App
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var appearanceObs: NSKeyValueObservation?

    func applicationDidFinishLaunching(_ notification: Notification) {
        dlog("didFinishLaunching, registering service \(SERVICE_NAME)")
        NSRegisterServicesProvider(self, SERVICE_NAME)
        dlog("service registered")

        installEditMenu()
        buildStatusItem()

        HotKey.shared.onTrigger = { [weak self] in self?.triggerLookup() }
        HotKey.shared.onShot = { [weak self] in self?.triggerScreenshot() }
        if !HotKey.shared.install() {
            dlog("hotkey conflict, ⌥⌘D may be taken by another app")
        }

        // 系统外观变化：auto 模式下重建窗口配色与文字
        appearanceObs = NSApp.observe(\.effectiveAppearance) { _, _ in
            DispatchQueue.main.async {
                guard ThemeMode.current == .auto else { return }
                dlog("system appearance changed, restyling")
                LookupController.shared.restyle()
            }
        }

        // 调试：启动即打开配置面板
        if CommandLine.arguments.contains("--ui-config") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                AIConfigWindow.shared.show()
            }
        }

        // 调试：验证无菜单栏模式下编辑快捷键能命中（⌘V 粘贴进 API Key 框）
        if CommandLine.arguments.contains("--keyeq-test") {
            let probe = "sk-KEYEQTEST-12345"
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(probe, forType: .string)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                AIConfigWindow.shared.show()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    guard let w = NSApp.windows.first(where: { $0.isVisible && $0.title == "AI 模型配置" }) else {
                        print("keyeq: no config window"); exit(1)
                    }
                    w.makeKey()
                    NSApp.activate(ignoringOtherApps: true)
                    let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                              timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: w.windowNumber, context: nil,
                                              characters: "v", charactersIgnoringModifiers: "v",
                                              isARepeat: false, keyCode: 9)
                    print("keyeq: active=\(NSApp.isActive) keyWin=\(NSApp.keyWindow?.title ?? "nil") wIsKey=\(w.isKeyWindow) fr=\(String(describing: w.firstResponder.map { type(of: $0) }))")
                    let hit = ev.flatMap { NSApp.mainMenu?.performKeyEquivalent(with: $0) } ?? false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        let a = AIConfigWindow.shared.debugKeyText
                        let sent = NSApp.sendAction(Selector(("paste:")), to: nil, from: nil)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            let b = AIConfigWindow.shared.debugKeyText
                            print("keyeq: menuMatched=\(hit) viaMenu=\(a == probe)(len \(a.count)) sendAction=\(sent) viaAction=\(b == probe)(len \(b.count))")
                            exit(0)
                        }
                    }
                }
            }
        }

        // 调试：启动即按给定文本打开查词窗口（验证短语/句子发音用）
        if let q = debugQuery, !q.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                LookupController.shared.show(query: q)
                // 调试：自动触发一次发音，验证 mp3 / 系统语音链路
                if let a = debugAccent {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                        Audio.shared.speak(q, accent: a)
                    }
                }
                // 调试：自动追问一次，验证底部输入条与回答渲染
                if let ask = debugAsk, !ask.isEmpty {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                        LookupController.shared.debugSubmitAsk(ask, web: debugAskWeb)
                    }
                }
                if CommandLine.arguments.contains("--focus-ask") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        LookupController.shared.debugFocusAsk()
                    }
                }
            }
        }

        // 调试：启动后用给定图片直接走一遍截图识别 → 查词（不真的调 screencapture）
        if let p = debugShotPath, let img = NSImage(contentsOfFile: p) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                LookupController.shared.showScreenshot(img)
                if let q = debugShotAsk, !q.isEmpty {
                    // 识别走完再自动追问一次：验证带图多模态追问链路
                    DispatchQueue.main.asyncAfter(deadline: .now() + 6.5) {
                        LookupController.shared.debugSubmitAsk(q, web: false)
                    }
                }
            }
        }

        // 首次运行引导授权：辅助功能权限是读取「其他 App 选中文字」的前提
        if !Selection.axTrusted, !UserDefaults.standard.bool(forKey: "axPrompted") {
            UserDefaults.standard.set(true, forKey: "axPrompted")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                dlog("prompting accessibility permission")
                Selection.requestAX()
            }
        }
    }

    // MARK: 状态栏
    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "text.magnifyingglass",
                                     accessibilityDescription: "查词翻译")
        item.button?.toolTip = "查词 / 翻译  ·  ⌥⌘D   ·   截图识别 ⌥⌘S"

        let menu = NSMenu()
        let lookup = NSMenuItem(title: "查词 / 翻译当前选中", action: #selector(menuLookup), keyEquivalent: "")
        lookup.target = self
        menu.addItem(lookup)

        let shot = NSMenuItem(title: "截图识别（⌥⌘S）", action: #selector(menuScreenshot), keyEquivalent: "")
        shot.target = self
        menu.addItem(shot)

        let key = NSMenuItem(title: "设置 AI 模型…", action: #selector(configureAIKey), keyEquivalent: "")
        key.target = self
        menu.addItem(key)

        let fromClip = NSMenuItem(title: "从剪贴板设置 Key", action: #selector(setKeyFromClipboard), keyEquivalent: "")
        fromClip.target = self
        menu.addItem(fromClip)

        let themeItem = NSMenuItem(title: "外观", action: nil, keyEquivalent: "")
        let themeMenu = NSMenu()
        for (i, mode) in ThemeMode.allCases.enumerated() {
            let it = NSMenuItem(title: mode.title, action: #selector(switchTheme(_:)), keyEquivalent: "")
            it.target = self
            it.tag = i
            it.state = (ThemeMode.current == mode) ? .on : .off
            themeMenu.addItem(it)
        }
        themeItem.submenu = themeMenu
        menu.addItem(themeItem)

        let perm = NSMenuItem(title: "辅助功能权限…", action: #selector(openAXSettings), keyEquivalent: "")
        perm.target = self
        menu.addItem(perm)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "退出", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        item.menu = menu
        statusItem = item
    }

    /// LSUIElement 应用没有菜单栏，AppKit 默认不建主菜单，⌘C/⌘V/⌘A 就不走键位路由。
    /// 装一份不显示的主菜单，把编辑快捷键还给文本框（配置窗口、追问输入框都受益）。
    private func installEditMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "退出 查词翻译",
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "编辑")
        editItem.submenu = edit
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(NSMenuItem.separator())
        edit.addItem(withTitle: "剪切", action: Selector(("cut:")), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: Selector(("copy:")), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: Selector(("paste:")), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: Selector(("selectAll:")), keyEquivalent: "a")

        NSApp.mainMenu = main
        dlog("edit menu installed: groups=\(main.items.count)")
    }

    @objc private func menuLookup() { triggerLookup() }

    @objc private func menuScreenshot() { triggerScreenshot() }

    /// 截图识别：框选屏幕区域 → 多模态模型 / 本地 OCR → 识别文字走查词
    func triggerScreenshot() {
        dlog("screenshot trigger")
        LookupController.shared.startScreenshot()
    }

    @objc private func configureAIKey() {
        AIConfigWindow.shared.show()
    }

    @objc private func setKeyFromClipboard() {
        let raw = (NSPasteboard.general.string(forType: .string) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw.count >= 12, !raw.contains(" ") else {
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = "剪贴板里没有可用的 Key"
            a.informativeText = "先在模型服务商控制台复制完整 Key，再点这一项。"
            a.runModal()
            return
        }
        // 先验证；连接成功才把 Key 写进钥匙串加密保存，全程不显示明文
        AIConfig.save(base: AIConfig.baseURL, model: AIConfig.model)
        dlog("clipboard key candidate, len=\(raw.count)")

        aiTestConnection(key: raw) { msg in
            DispatchQueue.main.async {
                let ok = msg.contains("成功") && AIConfig.setKey(raw)
                if ok { AICache.clear() }
                dlog("clipboard key verified ok=\(ok)")
                NSApp.activate(ignoringOtherApps: true)
                let r = NSAlert()
                r.messageText = ok ? "连接成功 · Key 已加密保存" : "连接失败 · Key 未保存"
                r.informativeText = ok ? "已存入钥匙串 \(AIConfig.maskedKey)" : msg
                r.addButton(withTitle: "好")
                r.runModal()
            }
        }
    }

    @objc private func switchTheme(_ sender: NSMenuItem) {
        let all = ThemeMode.allCases
        guard sender.tag >= 0, sender.tag < all.count else { return }
        ThemeMode.current = all[sender.tag]
        dlog("theme switched to \(all[sender.tag].rawValue)")
        LookupController.shared.restyle()
        // 刷新菜单勾选
        if let sub = (sender.menu) {
            for (i, it) in sub.items.enumerated() { it.state = (i == sender.tag) ? .on : .off }
        }
    }

    @objc private func openAXSettings() {
        NSWorkspace.shared.open(URL(string:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func quitApp() { NSApp.terminate(nil) }

    // MARK: 触发
    func triggerLookup() {
        dlog("hotkey fired · axTrusted=\(Selection.axTrusted)")
        guard Selection.axTrusted else {
            dlog("blocked: accessibility not granted for this binary")
            askPermission()
            return
        }
        guard let text = Selection.read() else {
            NSSound.beep()
            dlog("no selected text: AX failed and copy fallback returned nothing")
            return
        }
        dlog("hotkey lookup: \(text.prefix(40))")
        LookupController.shared.show(query: String(text.prefix(1200)))
    }

    private func askPermission() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "需要辅助功能权限"
        alert.informativeText = """
        读取其他 App 里选中的文字，需要「辅助功能」授权。

        开启后：选中文字 → ⌥⌘D，直接出结果。
        """
        alert.addButton(withTitle: "去授权")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn {
            Selection.requestAX()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.openAXSettings() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSUnregisterServicesProvider(SERVICE_NAME)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    @objc func lookupText(_ pboard: NSPasteboard,
                          userData: String,
                          error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let raw = (pboard.string(forType: .string) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            error.pointee = "未选中任何文本" as NSString
            return
        }
        dlog("lookupText received: \(raw.prefix(60))")
        let clipped = String(raw.prefix(1200))
        DispatchQueue.main.async {
            LookupController.shared.show(query: clipped)
        }
    }
}

// MARK: - 命令行入口（配置维护，不需要 GUI）
var debugQuery: String?
var debugAccent: Accent?
/// 调试：给定图片路径，启动后直接走一遍「截图识别 → 查词」
var debugShotPath: String?
/// 调试：截图识别完成后自动追问的问题（验证带图多模态追问）
var debugShotAsk: String?
/// 调试：打开面板后自动追问一次
var debugAsk: String?
var debugAskWeb = false
let argv = CommandLine.arguments
if argv.count >= 2 {
    let cmd = argv[1]
    func val(_ i: Int) -> String { argv.count > i ? argv[i] : "" }

    switch cmd {
    case "--show":
        debugQuery = val(2)
        if argv.count > 3 {
            switch argv[3] {
            case "uk": debugAccent = .uk
            case "us": debugAccent = .us
            case "cn": debugAccent = .cn
            default: break
            }
        }

    case "--shot-test":
        // 验证截图识别链路：--shot-test <图片路径>（本地 Vision OCR + 多模态模型，只打印结果）
        let path = val(2)
        guard let img = NSImage(contentsOfFile: path), let png = img.pngData() else {
            print("cannot load image:", path); exit(1)
        }
        print("image: \(Int(img.size.width))x\(Int(img.size.height)) png=\(png.count)B")
        let t0 = Date()
        let local = VisionOCR.recognize(img)
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        print("localOCR \(ms)ms \(local.count)chars: \(local)")
        if AIConfig.isConfigured {
            let sem = DispatchSemaphore(value: 0)
            AIVision.recognize(png) { text, err in
                print("model(\(AIConfig.visionModel)) err=\(err ?? "nil") text(\(text?.count ?? 0)chars): \(text ?? "nil")")
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 45)
        } else {
            print("model not configured: skip model")
        }
        exit(0)

    case "--show-shot":
        // 调试：启动后用给定图片走截图识别 UI 流程（可配合 screencapture 看面板）
        debugShotPath = val(2)
        if argv.count > 3 { debugShotAsk = val(3) }

    case "--set-vision":
        AIConfig.save(base: AIConfig.baseURL, model: AIConfig.model, vision: val(2))
        print("visionModel=\(AIConfig.visionModel) custom=\(AIConfig.hasCustomVisionModel)")
        exit(0)

    case "--set-image":
        AIConfig.save(base: AIConfig.baseURL, model: AIConfig.model, image: val(2))
        print("imageModel=\(AIConfig.imageModel)")
        exit(0)

    case "--set-video":
        AIConfig.save(base: AIConfig.baseURL, model: AIConfig.model, video: val(2))
        print("videoModel=\(AIConfig.videoModel)")
        exit(0)

    case "--audio-test":
        // 验证在线发音接口对单词 / 短语 / 句子的可用性（只看取流，不播放）
        let t = val(2)
        print("text: \(t)")
        print("canRemote: \(Audio.canRemote(t))")
        for a in [Accent.uk, .us] {
            guard let u = Audio.url(t, a) else {
                print("\(a.title): 无在线地址（超长或含中文）→ 走系统语音")
                continue
            }
            let d = Net.get(u.absoluteString, timeout: 6)
            let head = (d?.prefix(4) ?? Data()).map { String(format: "%02x", $0) }.joined()
            print("\(a.title): bytes=\(d?.count ?? 0) head=\(head)")
            print("    \(u.absoluteString)")
        }
        exit(0)

    case "--search-test":
        // 验证联网检索：只打印前几条结果，不调模型
        let q = val(2)
        let dbgURL = Net.build("https://cn.bing.com/search",
                               [("q", q), ("format", "rss"), ("count", "12")])
        print("url: \(dbgURL)")
        if let d = Net.get(dbgURL, timeout: 9) {
            print("raw \(d.count) bytes:")
            print(String(decoding: d.prefix(320), as: UTF8.self))
        }
        let hits = WebSearch.search(q, limit: 5)
        print("query: \(q)  hits=\(hits.count)")
        for (i, h) in hits.enumerated() {
            print("[\(i + 1)] \(h.title)")
            print("    \(h.snippet.prefix(120))")
            print("    \(h.link)")
        }
        exit(0)

    case "--ask-test":
        // 验证追问链路：--ask-test "划线内容" "问题" [web]
        let scope = val(2)
        let q = val(3)
        let useWeb = CommandLine.arguments.contains("web")
        var hits: [WebSearch.Hit] = []
        if useWeb {
            hits = WebSearch.search("\(scope) \(q)", limit: 5)
            print("web hits: \(hits.count)")
        }
        let msgs = AIPrompt.askMessages(query: scope, dict: nil, ai: nil, question: q, hits: hits)
        let s = AIStreamer()
        var acc = ""
        var done = false
        s.onDelta = { acc = $0 }
        s.onDone = { text in
            acc = text ?? acc
            done = true
        }
        s.start(messages: msgs, maxTokens: 900, temperature: 0.4)
        // CLI 环境没有 NSApplication 的 run loop，手动泵主队列等回调
        let deadline = Date().addingTimeInterval(60)
        while !done, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        print("--- answer (\(acc.count) chars) ---")
        print(acc)
        exit(0)

    case "--ask":
        // 调试：--ask "划线内容" "问题" [web]
        debugQuery = val(2)
        debugAsk = val(3)
        debugAskWeb = CommandLine.arguments.contains("web")
        if argv.count > 4, argv[4] == "web" { debugAskWeb = true }

    case "--tool-test":
        // 探测端点是否支持模型内置联网：tools:[{"type":"web_search"}]
        let key = AIConfig.apiKey ?? ""
        guard !AIConfig.baseURL.isEmpty, !AIConfig.model.isEmpty,
              let url = URL(string: AIConfig.baseURL + "/chat/completions") else {
            print("未配置接口地址或模型"); exit(1)
        }
        var req = URLRequest(url: url, timeoutInterval: 40)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let body: [String: Any] = [
            "model": AIConfig.model,
            "messages": [["role": "user", "content": val(2).isEmpty ? "今天上证指数多少点" : val(2)]],
            "tools": [["type": "web_search"]],
            "max_tokens": 300
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { d, r, e in
            print("status:", (r as? HTTPURLResponse)?.statusCode ?? -1)
            if let e = e { print("err:", e.localizedDescription) }
            if let d = d { print(String(decoding: d.prefix(800), as: UTF8.self)) }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 45)
        print("model:", AIConfig.model, "base:", AIConfig.baseURL)
        exit(0)

    case "--set-key":
        AIConfig.save(base: AIConfig.baseURL, model: AIConfig.model)
        let ok = AIConfig.setKey(val(2))
        print("keychainOk=\(ok) hasKey=\(AIConfig.hasKey) base=\(AIConfig.baseURL) model=\(AIConfig.model) len=\(val(2).count)")
        exit(0)

    case "--set-base":
        AIConfig.save(base: val(2), model: AIConfig.model)
        print("base=\(AIConfig.baseURL)")
        exit(0)

    case "--set-model":
        AIConfig.save(base: AIConfig.baseURL, model: val(2))
        print("model=\(AIConfig.model)")
        exit(0)

    case "--config":
        let o = AIConfig.load()
        let raw = (try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        print("file: \(AIConfig.file.path)")
        print(raw)
        print("effective base=\(AIConfig.baseURL) model=\(AIConfig.model) vision=\(AIConfig.visionModel) image=\(AIConfig.imageModel) video=\(AIConfig.videoModel) hasKey=\(AIConfig.hasKey)")
        exit(0)

    case "--selftest":
        let sem = DispatchSemaphore(value: 0)
        aiTestConnection { msg in print("selftest: \(msg)"); sem.signal() }
        _ = sem.wait(timeout: .now() + 30)
        exit(0)

    default:
        break
    }
}

// MARK: - 入口
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
