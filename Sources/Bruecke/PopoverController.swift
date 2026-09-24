import AppKit
import SwiftUI

// Borderless panel'ler varsayılan olarak anahtar (key) olamaz → metin alanı odak
// alamaz. Arama kutusuna yazabilmek için bunu geçersiz kılıyoruz.
final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
final class PopoverController {
    private var panel: NSPanel?
    private var clickMonitor: Any?
    private var escMonitor: Any?
    private var escGlobalMonitor: Any?
    private let speaker: Speaker

    // Kullanıcı paneli kendisi kapattı (ESC / dışarı tıklama). AppDelegate bunu
    // dinleyip bekleyen aramayı iptal eder — kapatılan kartın yerine sonradan
    // sonuç kartı fırlamaz.
    var onUserDismiss: (() -> Void)?
    // Kart içi gezinme: tıklanan kelime AppDelegate'e iletilir (yeni arama başlatılır).
    var onNavigate: ((String) -> Void)?
    // Geri oku: AppDelegate'in kart belleğinde bir önceki karta döner.
    var onBack: (() -> Void)?

    // Yükleme kartı → sonuç kartı geçişinde kart aynı noktada kalsın diye
    // son panelin sol-üst köşesini hatırlarız.
    private var storedAnchor: NSPoint?

    // Görünen son kart (geri dönüş belleği için AppDelegate okur).
    private(set) var currentEntry: WordEntry?

    init(speaker: Speaker) {
        self.speaker = speaker
    }

    func show(entry: WordEntry, at screenPoint: NSPoint? = nil, canGoBack: Bool = false) {
        // Yükleme kartının yerine geçiyorsak aynı noktada aç (anlık takas, titreme yok).
        let replacing = panel != nil
        let anchor = screenPoint ?? storedAnchor ?? NSEvent.mouseLocation
        close()

        // Ölçüm ve sınırlama kartın açıldığı ekrana göre yapılmalı; NSScreen.main
        // klavye odağındaki ekranı verir, çok monitörlüde imlecin ekranı olmayabilir.
        let screen = NSScreen.screens.first { $0.frame.contains(anchor) } ?? NSScreen.main

        // İki aşamalı ölçüm: önce doğal boy (maxHeight nil). Doğal yükseklik ekrana
        // sığmıyorsa kart kırpılmaz; içerik kaydırılabilir versiyonla (maxHeight
        // dolu) yeniden kurulur ve yükseklik sığana sabitlenir.
        let makeRoot: (CGFloat?) -> WordCardView = { maxHeight in
            WordCardView(
                entry: entry,
                speaker: self.speaker,
                onNavigate: { [weak self] word in self?.onNavigate?(word) },
                onBack: canGoBack ? { [weak self] in self?.onBack?() } : nil,
                onClose: { [weak self] in self?.dismissByUser() },
                maxHeight: maxHeight
            )
        }
        let hosting = NSHostingView(rootView: makeRoot(nil))
        hosting.layout()
        var size = hosting.fittingSize

        if let visible = screen?.visibleFrame, size.height > visible.height - 16 {
            let maxH = visible.height - 16
            hosting.rootView = makeRoot(maxH)
            hosting.layout()
            size.height = maxH
        }

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.becomesKeyOnlyIfNeeded = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.contentView = hosting

        // Kart varsayılan olarak anchor'ın altına açılır. Bu konum ekranın alt
        // sınırının altına düşüyorsa ve anchor'ın üstünde yeterli yer varsa kart
        // yukarı doğru açılır; sınır koruması her iki durumda da clamp'e düşer.
        var origin = NSPoint(x: anchor.x, y: anchor.y - size.height)
        if let visible = screen?.visibleFrame,
           origin.y < visible.minY,
           anchor.y + 6 + size.height <= visible.maxY - 8 {
            origin.y = anchor.y + 6
        }
        panel.setFrameOrigin(clamp(origin, size: size, on: screen))
        panel.orderFrontRegardless()
        self.panel = panel
        self.currentEntry = entry
        storedAnchor = anchor

        if !replacing { fadeIn(panel) }
        installDismissMonitors()
    }

    // Sonuç beklenirken anında görünen küçük "çevriliyor" kartı — kullanıcı
    // kısayola bastığı an bir şey olduğunu görür, ekran boş kalmaz.
    func showLoading(term: String, at screenPoint: NSPoint? = nil) {
        let anchor = screenPoint ?? storedAnchor ?? NSEvent.mouseLocation
        close()

        let screen = NSScreen.screens.first { $0.frame.contains(anchor) } ?? NSScreen.main

        let root = LoadingCardView(term: term)
        let hosting = NSHostingView(rootView: root)
        hosting.layout()
        let size = hosting.fittingSize

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.becomesKeyOnlyIfNeeded = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.contentView = hosting

        panel.setFrameOrigin(clamp(NSPoint(x: anchor.x, y: anchor.y - size.height), size: size, on: screen))
        panel.orderFrontRegardless()
        self.panel = panel
        storedAnchor = anchor

        fadeIn(panel)
        installDismissMonitors()
    }

    private func fadeIn(_ panel: NSPanel) {
        panel.alphaValue = 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
    }

    // Kelime seçmeden doğrudan yazıp çevirmek için klavye alan arama kutusu.
    // Kullanıcı Enter'a basınca onSubmit çağrılır; sonuç kartı gösterilince
    // (present → show) bu panel otomatik kapanır (show önce close() çağırır).
    func showSearch(at screenPoint: NSPoint, initialText: String = "", onSubmit: @escaping (String, LookupDirection) -> Void) {
        close()

        let screen = NSScreen.screens.first { $0.frame.contains(screenPoint) } ?? NSScreen.main

        let root = DictionarySearchView(initialText: initialText, onSubmit: onSubmit)
        let hosting = NSHostingView(rootView: root)
        hosting.layout()
        let size = hosting.fittingSize

        let panel = KeyablePanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true

        // Kenarlık temizliği: pencere anahtar/aktif olunca hosting katmanı köşelerde
        // opak bir dikdörtgen çizip cam kartın yuvarlak köşelerinin dışını siyah
        // bırakıyordu. Katmanı şeffaflaştırıp aynı 24px yuvarlağa kırpıyoruz; böylece
        // pencere gölgesi de yuvarlak biçime uyuyor (invalidateShadow ile tazelenir).
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.layer?.cornerRadius = 24
        hosting.layer?.cornerCurve = .continuous
        hosting.layer?.masksToBounds = true
        panel.contentView = hosting

        panel.setFrameOrigin(clamp(NSPoint(x: screenPoint.x, y: screenPoint.y - size.height), size: size, on: screen))
        NSApp.activate(ignoringOtherApps: true)   // menü çubuğu uygulaması → alan odak alabilsin
        panel.makeKeyAndOrderFront(nil)
        panel.invalidateShadow()
        self.panel = panel
        storedAnchor = NSPoint(x: panel.frame.minX, y: panel.frame.maxY)

        fadeIn(panel)
        installDismissMonitors()
    }

    // Dışarı tıklama ve ESC ile kapatma izleyicileri (hem kart hem arama kutusu için).
    private func installDismissMonitors() {
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self else { return }
            // Kaydırma çubuğunu fareyle sürüklemek kartı kapatmasın: tıklama noktası
            // panel çerçevesi içindeyse karta dokunulmuş demektir, kapatmadan dön.
            // (mouseLocation, mouseDown anında global koordinatta tıklama noktasıdır.)
            if let frame = self.panel?.frame, frame.contains(NSEvent.mouseLocation) { return }
            self.dismissByUser()
        }
        // ESC ile kapatma: panel anahtar olmayabileceği için hem yerel hem genel izleyici koy.
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            if event.keyCode == 53 { self?.dismissByUser(); return nil }
            return event
        }
        escGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            if event.keyCode == 53 { self?.dismissByUser() }
        }
    }

    // Kullanıcının kendi kapatması: bekleyen arama da iptal edilsin, konum unutulsun.
    private func dismissByUser() {
        close()
        storedAnchor = nil
        onUserDismiss?()
    }

    // max en dışta: kart ekrandan büyük olsa bile alt/sol kenarın dışına inmez;
    // eski sırada (min dışta) dev kart origin'i ekran altına kaydırıyordu.
    private func clamp(_ origin: NSPoint, size: NSSize, on screen: NSScreen?) -> NSPoint {
        guard let visible = screen?.visibleFrame else { return origin }
        var p = origin
        p.x = max(min(p.x, visible.maxX - size.width - 8), visible.minX + 8)
        p.y = max(min(p.y, visible.maxY - size.height - 8), visible.minY + 8)
        return p
    }

    func close() {
        panel?.orderOut(nil)
        panel = nil
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
        if let m = escMonitor { NSEvent.removeMonitor(m); escMonitor = nil }
        if let m = escGlobalMonitor { NSEvent.removeMonitor(m); escGlobalMonitor = nil }
    }
}
