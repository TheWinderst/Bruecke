# GÖREV: Brücke kartı çok uzun metinlerde ekrandan taşıyor, düzelt

Proje: `.` (Swift Package Manager, macOS menü
çubuğu uygulaması, SwiftUI + AppKit karışık). Derleme: repo kökünde `./build.sh`
(içinde `swift build -c release` var, sonra `.build/Bruecke.app` paketini kurar).

## Hata (kullanıcının gördüğü)

Uzun bir paragraf çevrildiğinde çıkan sonuç kartı ekrana sığmıyor: kart ekranın
altından taşıyor, alt kısmı (örnek cümleler, alttaki butonlar) görünmüyor ve
kaydırılamıyor da, çünkü kartın içinde kaydırma alanı yok.

## Kök sebep (kodda tam yeri)

**1. `Sources/Bruecke/PopoverController.swift`, `show(entry:at:canGoBack:)`, satır 52-63:**

```swift
let hosting = NSHostingView(rootView: root)
hosting.layout()
var size = hosting.fittingSize

if let screen = NSScreen.main {
    let maxH = screen.visibleFrame.height - 16
    if size.height > maxH {
        size.height = maxH
        hosting.setFrameSize(size)
    }
}
```

Yükseklik sadece kırpılıyor. `WordCardView` içinde `ScrollView` olmadığı için
kırpılan kısım erişilemez oluyor: içerik yok olmuyor, görünmez oluyor.

**2. Aynı dosya, `clamp(_:size:)`, satır 199-206:**

```swift
p.y = min(max(p.y, visible.minY + 8), visible.maxY - size.height - 8)
```

`size.height` görünür alandan büyük olduğunda `visible.maxY - size.height - 8`
değeri `visible.minY + 8` değerinden KÜÇÜK oluyor, dıştaki `min(...)` bu küçük
değeri seçiyor ve kart ekranın altına kayıyor. Alt sınır güvencesi bu sırayla
çalışmıyor; `max` en dışta olmalı.

**3. Aynı `clamp` ve `show` `NSScreen.main` kullanıyor:** çok monitörlü kurulumda
`NSScreen.main` klavye odağındaki ekrandır, kartın açıldığı ekran olmayabilir.
Ölçüm ve sınırlama, imlecin (anchor) bulunduğu ekrana göre yapılmalı.

**4. `Sources/Bruecke/WordCardView.swift`, satır 21-38 ve 40-105:** kartın gövdesi
düz bir `VStack`, kaydırma yok, yükseklik sınırı kavramı yok.

## Yapılacaklar

### A) `WordCardView.swift`

1. Yapıya yeni bir isteğe bağlı özellik ekle:
   ```swift
   var maxHeight: CGFloat? = nil
   ```
   Varsayılan `nil` olmalı; böylece mevcut çağrılar (SavedWordsView, önizlemeler)
   bozulmadan derlenir.

2. `body` içinde, `coach.isActive` olmayan dalda (`content` gösterilen dal):
   - `maxHeight` `nil` ise bugünkü davranış aynen kalsın (kaydırma yok, doğal boy).
   - `maxHeight` doluysa `content` dikey `ScrollView` içine alınsın ve yüksekliği
     `maxHeight` olarak sabitlensin:
     ```swift
     ScrollView(.vertical, showsIndicators: true) { content }
         .frame(height: maxHeight)
         .scrollBounceBehavior(.basedOnSize)   // macOS 14+; hedef zaten üstü
     ```
3. `.frame(width: 380, alignment: .leading)` ve `.modifier(GlassCardBG())`
   sırası DEĞİŞMESİN: cam yüzey ve 24 px yuvarlak köşe en dışta kalmalı, kaydırma
   camın İÇİNDE olmalı. Kaydırılan içeriğin köşelerden taşmaması için `ScrollView`
   `RoundedRectangle(cornerRadius: 24, style: .continuous)` ile kırpılsın
   (`.clipShape`). Köşelerde kare/siyah bir alan görünürse yamalama yapma, kırpma
   şeklini düzelt.
4. `content` içindeki `.padding(18)` ve tüm iç yerleşim aynen kalsın. Başlık
   satırını sabitleme (sticky header) YAPMA: kartın tamamı birlikte kaysın.
   `PracticeView` dalına dokunma.

### B) `PopoverController.swift`

1. `show(entry:at:canGoBack:)` içinde ekranı anchor noktasından bul:
   ```swift
   let screen = NSScreen.screens.first { $0.frame.contains(anchor) } ?? NSScreen.main
   ```
2. Kullanılabilir yükseklik: `screen.visibleFrame.height - 16`.
3. İki aşamalı ölçüm yap, kırpma yapma:
   - Önce `maxHeight: nil` ile `NSHostingView` kur, `layout()`, `fittingSize` al
     (doğal yükseklik).
   - Doğal yükseklik kullanılabilir yükseklikten büyükse `hosting.rootView`'i
     `maxHeight: kullanılabilir` verilmiş yeni `WordCardView` ile değiştir,
     tekrar `layout()` çağır, `size.height = kullanılabilir` yap.
   - `hosting.setFrameSize` ile küçültme numarası KALDIRILSIN.
4. Konumlandırma: kart öncelikle bugünkü gibi anchor'ın ALTINA açılsın
   (`anchor.y - size.height`). Bu konum ekranın alt sınırının altına düşüyorsa ve
   anchor'ın ÜSTÜNDE yeterli yer varsa kart yukarı doğru açılsın
   (`origin.y = anchor.y + 6`). İki durumda da sonuç `clamp`'ten geçsin.
5. `clamp` düzeltilsin ve hangi ekranda çalışacağını parametre olarak alsın:
   ```swift
   private func clamp(_ origin: NSPoint, size: NSSize, on screen: NSScreen?) -> NSPoint {
       guard let visible = screen?.visibleFrame else { return origin }
       var p = origin
       p.x = max(min(p.x, visible.maxX - size.width - 8), visible.minX + 8)
       p.y = max(min(p.y, visible.maxY - size.height - 8), visible.minY + 8)
       return p
   }
   ```
   `max` en dışta olacak: kart hiçbir koşulda alt kenarın altına inmesin.
6. `showLoading` ve `showSearch` de aynı düzeltilmiş `clamp`'i kullansın (onlar da
   şu an `NSScreen.main` üzerinden çalışıyor). Bu iki kartın içeriği kısa, onlara
   kaydırma EKLEME, sadece ekran ve sınır hesabı düzelsin.

### C) Kaydırırken kart kapanmasın

Panel `nonactivatingPanel` ve dışarı tıklamayı `addGlobalMonitorForEvents` ile
dinliyor (satır 179-181). Kaydırma çubuğunu fareyle sürüklemek kartı kapatıyorsa,
kapatmadan önce tıklama noktasının panel çerçevesi içinde olup olmadığını kontrol
et; içerideyse kapatma. Trackpad ile kaydırma zaten mouseDown üretmez, onu test
etmen yeter.

## Kabul ölçütleri (hepsi tek tek denenecek)

1. `./build.sh` uyarısız derlenir, uygulama açılır.
2. Kısa bir kelime (örn. `Haus`) çevrildiğinde kart ESKİSİYLE BİREBİR AYNI:
   kaydırma çubuğu yok, boy doğal, hiçbir görsel fark yok.
3. 3000+ karakterlik bir Almanca paragraf çevrildiğinde:
   - kartın üstü ekranın üst kenarını, altı alt kenarını AŞMIYOR,
   - kart dikeyde kaydırılabiliyor,
   - en alta kaydırınca alttaki butonlar (footer) tam görünüyor ve tıklanabiliyor,
   - 24 px yuvarlak köşeler bozulmuyor, köşelerde kare/siyah alan yok.
4. Kart ekranın en altındaki bir kelimeden açıldığında yukarı doğru açılıyor,
   ekran dışına taşmıyor.
5. ESC ve dışarı tıklama hâlâ kartı kapatıyor; kaydırma kartı kapatmıyor.
6. Çok monitörlü kurulumda kart, imlecin bulunduğu ekranın sınırlarına göre
   yerleşiyor (tek monitörde bu maddeyi atla, kodun doğru ekranı bulduğunu göster).

## Sınırlar

- SADECE `Sources/Bruecke/PopoverController.swift` ve
  `Sources/Bruecke/WordCardView.swift` dosyalarına dokun. Başka dosya değiştirme.
- Tasarımı DEĞİŞTİRME: renk, yazı tipi, boşluk, köşe yarıçapı, cam efekti, kart
  genişliği (380) aynı kalacak. Bu bir hata düzeltmesi, tasarım turu değil.
- Yeni bağımlılık ekleme, `Package.swift` dosyasına dokunma.
- Kod yorumları Türkçe ve mevcut dosyalardaki üslupla aynı olsun (neden yazıldığını
  anlatan kısa yorum, satır satır anlatım değil).
- İşin sonunda değiştirdiğin dosyaları tam yoluyla listele ve her dosyada ne
  yaptığını 1-2 cümleyle özetle.
