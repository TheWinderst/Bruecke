import Foundation

// Çeviri kaynağı soyutlaması.
//  • .google : Google'ın anahtarsız/halka açık çeviri uçları — en iyi Almanca→Türkçe
//              kalitesi ve "diğer anlamlar" alternatifleri. Varsayılan. (Resmî değildir;
//              Google ile bağlantılı değildir — README'deki nota bakınız.)
//              Kısıtlamaya (HTTP 429) karşı üç katmanlı zincir: asıl uç → Chrome
//              sözlük eklentisinin ucu (ayrı kota sınıfı) → MyMemory (bağımsız,
//              günlük ~5000 kelime ücretsiz). Kısıtlama anında bir sonrakine
//              geçilir; kullanıcı beklemez, kart yine çeviriyle dolar.
//  • .libre  : LibreTranslate — tamamen açık kaynak bir alternatif. Tek bir çeviri döner,
//              alternatif anlam vermez ve çalışan bir sunucu gerektirir.
enum TranslateEngineConfig {
    case google
    case libre(endpoint: String)
}

// Çevirinin neden başarısız olduğu — kart doğru mesajı gösterebilsin diye ayrılır.
// .rateLimit: tüm ücretsiz uçlar IP'yi geçici olarak kısıtladı (HTTP 429 / kota);
//             internet kesik değildir, bekleyip tekrar denemek işe yarar.
enum TranslateFailure {
    case network
    case rateLimit
}

enum TranslateClient {
    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 10
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    // İstek kapısı: aynı uca giden istekler arasına minimum boşluk koyar (eşzamanlı
    // patlamalar 429'u birebir tetikliyordu) ve 429 gelince ucu soğutur. Soğuma
    // sırasında isBlocked=true döner — zincir bir sonraki uca anında geçer, kimse
    // soğumayı beklemez. Her Google ucu kendi kota sınıfına sahip olduğu için
    // ayrı kapı kullanır; MyMemory'nin kendi kota yönetimi olduğundan kapısızdır.
    private final class Gate {
        private let spacing: TimeInterval
        private let lock = NSLock()
        private var nextSlot = Date.distantPast
        private var blockedUntil = Date.distantPast

        init(spacing: TimeInterval) { self.spacing = spacing }

        var isBlocked: Bool {
            lock.lock(); defer { lock.unlock() }
            return blockedUntil > Date()
        }

        // Ucu verilen süre boyunca kapatır; süre uzarsa en uzunu geçerli kalır.
        func coolDown(_ seconds: TimeInterval) {
            lock.lock()
            blockedUntil = max(blockedUntil, Date().addingTimeInterval(seconds))
            lock.unlock()
        }

        func schedule(_ work: @escaping () -> Void) {
            lock.lock()
            let fireAt = max(Date(), nextSlot, blockedUntil)
            nextSlot = fireAt.addingTimeInterval(spacing)
            lock.unlock()
            DispatchQueue.global().asyncAfter(
                deadline: .now() + fireAt.timeIntervalSinceNow, execute: work)
        }
    }

    private static let mainGate = Gate(spacing: 0.3)
    private static let auxGate = Gate(spacing: 0.3)

    // Ana çeviri + (varsa) alternatif anlamlar. failure != nil → zincirin tüm
    // halkaları başarısız (boş sonuçtan ayırt edilir).
    static func word(_ text: String, from sl: String = "de", to tl: String,
                     engine: TranslateEngineConfig,
                     completion: @escaping (_ main: String?, _ alternates: [String], _ failure: TranslateFailure?) -> Void) {
        switch engine {
        case .google:
            chain(text, sl: sl, tl: tl, wantAlts: true, completion: completion)
        case .libre(let endpoint):
            libre(text, sl: sl, tl: tl, endpoint: endpoint) { main, failure in
                completion(main, [], failure)
            }
        }
    }

    // Tek yönlü düz çeviri (alternatifsiz) — İngilizce ve örnek cümleler için.
    static func simple(_ text: String, from sl: String = "de", to tl: String,
                       engine: TranslateEngineConfig,
                       completion: @escaping (_ result: String?, _ failure: TranslateFailure?) -> Void) {
        switch engine {
        case .google:
            chain(text, sl: sl, tl: tl, wantAlts: false) { main, _, failure in
                completion(main, failure)
            }
        case .libre(let endpoint):
            libre(text, sl: sl, tl: tl, endpoint: endpoint, completion: completion)
        }
    }

    // MARK: - Google zinciri

    // asıl uç → Chrome sözlük ucu → MyMemory. Bir halka kısıtlıysa/boş döndüyse
    // sorulmadan sonrakine geçilir; sonuç ilk başarılı halkadan gelir.
    private static func chain(_ text: String, sl: String, tl: String, wantAlts: Bool,
                              completion: @escaping (String?, [String], TranslateFailure?) -> Void) {
        primary(text, sl: sl, tl: tl) { main, alts, failure in
            if let main {
                completion(main, wantAlts ? alts : [], nil)
                return
            }
            guard failure != nil else { completion(nil, [], .network); return }
            clients5(text, sl: sl, tl: tl) { second, failure2 in
                if let second {
                    completion(second, [], nil)
                    return
                }
                myMemory(text, sl: sl, tl: tl, wantAlts: wantAlts) { third, alts3, failure3 in
                    completion(third, alts3, failure3 ?? failure2 ?? failure)
                }
            }
        }
    }

    // 1) Asıl uç (translate_a/single, client=gtx): en iyi kalite + alternatifler.
    private static func primary(_ text: String, sl: String, tl: String,
                                completion: @escaping (String?, [String], TranslateFailure?) -> Void) {
        if mainGate.isBlocked { completion(nil, [], .rateLimit); return }
        guard let url = googleSingleURL(text, sl: sl, tl: tl, extra: "&dt=bd") else {
            completion(nil, [], .network); return
        }
        mainGate.schedule {
            session.dataTask(with: url) { data, response, error in
                if let http = response as? HTTPURLResponse, http.statusCode == 429 {
                    alog("translate http 429 — asıl uç 2dk soğutuluyor, yedek uca geçiliyor")
                    mainGate.coolDown(120)
                    completion(nil, [], .rateLimit)
                    return
                }
                if let fail = classifyFailure(data, response, error) {
                    completion(nil, [], fail); return
                }
                // Sözlük hücresi (dt=bd) insan onaylı karşılıklar taşır ve tek
                // kelimede makine çevirisinden iyidir: "überrumpeln" makinede
                // "sürpriz" çıkarken sözlükte "şaşırtmak / gafil avlamak" vardır.
                // Hücrenin konumu isteğe göre değişir (yalnız bd: dizin 1,
                // dt=t ile birlikte: dizin 3) — bu yüzden tüm üst düzey diziler
                // taranır; içinde [tür etiketi, terim listesi] biçiminde grup
                // barındıran dizi sözlük hücresidir. Cümle dizisinin grupları
                // ikinci öğe olarak düz metin taşıdığından yanlış eşleşmez.
                // Cümle ve uzun metinde hücre yoktur; makine çevirisi ana
                // sonuç olarak kalır.
                var alts: [String] = []
                if let data, let json = try? JSONSerialization.jsonObject(with: data) as? [Any] {
                    for node in json {
                        guard let board = node as? [Any] else { continue }
                        for grp in board {
                            guard let g = grp as? [Any], g.count > 1,
                                  g[0] is String, let terms = g[1] as? [String]
                            else { continue }
                            for t in terms where !alts.contains(where: { $0.caseInsensitiveCompare(t) == .orderedSame }) {
                                alts.append(t)
                            }
                        }
                    }
                }
                let main = alts.first ?? joinedTranslation(from: data)
                if let m = main { alts.removeAll { $0.caseInsensitiveCompare(m) == .orderedSame } }
                completion(main, Array(alts.prefix(4)), nil)
            }.resume()
        }
    }

    // 2) Chrome sözlük eklentisinin ucu (clients5, client=dict-chrome-ex): aynı
    // Google kalitesi, ayrı kota sınıfı. Yanıt ["çeviri"] biçiminde düz dizidir.
    private static func clients5(_ text: String, sl: String, tl: String,
                                 completion: @escaping (String?, TranslateFailure?) -> Void) {
        if auxGate.isBlocked { completion(nil, .rateLimit); return }
        guard let q = encode(text),
              let url = URL(string: "https://clients5.google.com/translate_a/t?client=dict-chrome-ex&sl=\(sl)&tl=\(tl)&q=\(q)")
        else { completion(nil, .network); return }
        auxGate.schedule {
            session.dataTask(with: url) { data, response, error in
                if let http = response as? HTTPURLResponse, http.statusCode == 429 {
                    alog("translate(clients5) http 429 — uç 2dk soğutuluyor")
                    auxGate.coolDown(120)
                    completion(nil, .rateLimit)
                    return
                }
                if let fail = classifyFailure(data, response, error) { completion(nil, fail); return }
                if let data, let json = try? JSONSerialization.jsonObject(with: data) as? [Any] {
                    let parts = json.compactMap { $0 as? String }
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    let joined = parts.joined(separator: " ")
                    if !joined.isEmpty { completion(joined, nil); return }
                }
                completion(nil, .network)
            }.resume()
        }
    }

    // 3) MyMemory: Google'dan bağımsız çeviri belleği. matches alanındaki girdiler
    // alternatif anlam olarak da değerlendirilir.
    private static func myMemory(_ text: String, sl: String, tl: String, wantAlts: Bool,
                                 completion: @escaping (String?, [String], TranslateFailure?) -> Void) {
        guard let q = encode(text),
              let url = URL(string: "https://api.mymemory.translated.net/get?q=\(q)&langpair=\(sl)|\(tl)")
        else { completion(nil, [], .network); return }
        session.dataTask(with: url) { data, response, error in
            if let fail = classifyFailure(data, response, error) { completion(nil, [], fail); return }
            guard let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rd = obj["responseData"] as? [String: Any],
                  let t = rd["translatedText"] as? String
            else { completion(nil, [], .network); return }
            let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
            // Kota bitince çeviri yerine uyarı metni döner — bunu sonuç sayma.
            if trimmed.isEmpty || trimmed.uppercased().hasPrefix("MYMEMORY WARNING")
                || (obj["quotaFinished"] as? Bool == true) {
                completion(nil, [], .rateLimit)
                return
            }
            var alts: [String] = []
            if wantAlts, let matches = obj["matches"] as? [[String: Any]] {
                for m in matches {
                    if let tr = m["translation"] as? String, !tr.isEmpty,
                       tr.caseInsensitiveCompare(trimmed) != .orderedSame, !alts.contains(tr) {
                        alts.append(tr)
                    }
                }
            }
            completion(trimmed, Array(alts.prefix(4)), nil)
        }.resume()
    }

    // Google yanıtının ana cümlesini çıkarır (iki yerde kopyalanmıştı — tek yere alındı).
    private static func joinedTranslation(from data: Data?) -> String? {
        guard let data, let json = try? JSONSerialization.jsonObject(with: data) as? [Any],
              let segments = json.first as? [Any] else { return nil }
        var parts: [String] = []
        for s in segments { if let a = s as? [Any], let t = a.first as? String { parts.append(t) } }
        let joined = parts.joined()
        return joined.isEmpty ? nil : joined
    }

    private static func googleSingleURL(_ text: String, sl: String, tl: String, extra: String) -> URL? {
        guard let q = encode(text) else { return nil }
        return URL(string: "https://translate.googleapis.com/translate_a/single?client=gtx&sl=\(sl)&tl=\(tl)&dt=t\(extra)&q=\(q)")
    }

    // MARK: - LibreTranslate

    private static func libre(_ text: String, sl: String, tl: String, endpoint: String,
                              completion: @escaping (String?, TranslateFailure?) -> Void) {
        let base = endpoint.trimmingCharacters(in: .whitespaces).hasSuffix("/")
            ? String(endpoint.dropLast()) : endpoint.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: base + "/translate") else { completion(nil, .network); return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["q": text, "source": sl, "target": tl, "format": "text"]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        session.dataTask(with: req) { data, response, error in
            if let fail = classifyFailure(data, response, error) { completion(nil, fail); return }
            if let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let t = obj["translatedText"] as? String, !t.isEmpty {
                completion(t, nil)
            } else {
                completion(nil, .network)
            }
        }.resume()
    }

    // MARK: - Ortak

    // Sorgu değeri için katı yüzde-kodlama (& ? + = gibi alt-ayraçları da kaçırır).
    static func encode(_ text: String) -> String? {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed)
    }

    // Taşıma/HTTP hatasını sınıflar. 429'u ayırır ki kart "internet yok" yerine
    // "geçici kısıtlama" diyebilsin; geri kalan her hata .network'tür.
    private static func classifyFailure(_ data: Data?, _ response: URLResponse?, _ error: Error?) -> TranslateFailure? {
        if error != nil { return .network }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            alog("translate http \(http.statusCode) host=\(http.url?.host ?? "?")")
            return http.statusCode == 429 ? .rateLimit : .network
        }
        return data == nil ? .network : nil
    }
}
