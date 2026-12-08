// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
import MetalKit
import SwiftUI
import Translation
import UIKit

struct ContentView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var translator: SubtitleTranslator
    @State private var signingIn = false
    @State private var browsing = false
    @State private var fullScreen = false
    @State private var side = 0 // which side the correction sliders act on
    @FocusState private var editingNames: Bool

    init(model: AppModel) {
        self.model = model
        translator = model.translator
    }

    var body: some View {
        NavigationStack {
            Form {
                statusSection
                diagnosticsSection
                browserSection
                if model.link != .idle && model.displayText == nil {
                    Section {
                        if !fullScreen { // one picture at a time
                            PhonePreview(model: model)
                                .aspectRatio(16 / 9, contentMode: .fit)
                                .overlay { SubtitleOverlay(translator: translator) }
                                .environment(\.layoutDirection, .leftToRight)
                        }
                        Button("ملء الشاشة على الآيفون") { fullScreen = true }
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Text(model.pictureText.isEmpty ? "ينتظر الفيديو" : model.pictureText)
                                .font(.footnote)
                        }
                    }
                }
                if model.console == nil {
                    pairingSection
                } else {
                    consoleSection
                    qualitySection
                }
                translationSection
                motionSection
                claritySection
                aiSection
                expandSection
                colorSection
                correctionSection
                glowSection
                capabilitySection
                logSection
                aboutSection
            }
            .navigationTitle("BeastPlay")
            .fullScreenCover(isPresented: $fullScreen) { fullScreenPicture }
            // Only one screen may draw the stream at a time.
            .onChange(of: model.displayText) { _, text in
                if text != nil { fullScreen = false }
            }
        }
        // Drawn over the controls, not presented as a new screen: iOS keeps the glasses scene
        // only while the screen that asked for it is presented.
        .overlay {
            if browsing {
                GlassesBrowser(model: model, feed: model.screenFeed) { browsing = false }
            }
        }
        // Apple's translation session lives only as long as a view that asked for it.
        .translationTask(translator.configuration) { session in
            await translator.serve(session)
        }
        .environment(\.layoutDirection, .rightToLeft)
    }

    private var browserSection: some View {
        Section {
            Button("افتح المتصفح على النظارة") { browsing = true }
            Text("آخر حالة: \(model.screenFeed.status)").font(.footnote)
        } header: {
            Text("متصفح مع تصحيح الانحراف (تجريبي)")
        } footer: {
            Text("«مباشر»: الصفحة نفسها تنتقل إلى النظارة وتتحكم بها من التلفون، دون تصحيح الانحراف. «تصحيح» (تجريبي): يلتقط شاشة التطبيق هو فقط ويمررها على التصحيح دون حفظ أو إرسال أي صورة، وقد يرفضه iOS والنظارة موصولة، والمحتوى المحمي قد يظهر أسود. فتح المتصفح يقطع بث PS5.")
        }
    }

    private var fullScreenPicture: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            PhonePreview(model: model)
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay { SubtitleOverlay(translator: translator) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
            Button {
                fullScreen = false
            } label: {
                Image(systemName: "xmark.circle.fill").font(.title)
            }
            .accessibilityLabel("اخرج من ملء الشاشة")
            .tint(.white.opacity(0.35))
            .padding()
        }
        .environment(\.layoutDirection, .leftToRight)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
    }

    private var statusSection: some View {
        Section("الحالة") {
            LabeledContent("النظارة", value: model.displayText ?? "غير موصولة")
            LabeledContent("يد التحكم", value: model.gamepadName ?? "غير موصولة")
            if !model.message.isEmpty {
                Text(model.message)
            }
        }
    }

    private var diagnosticsSection: some View {
        Section {
            Button("انسخ سجل التشخيص") {
                let text = Trail.contents()
                UIPasteboard.general.string = text
                model.message = text.isEmpty ? "السجل فارغ." : "نُسخ السجل. الصقه في المحادثة."
            }
            Button("امسح سجل التشخيص", role: .destructive) {
                Trail.clear()
                model.message = "مُسح السجل."
            }
        } header: {
            Text("التشخيص")
        } footer: {
            Text("خطوات آخر محاولة ربط أو تسجيل دخول أو اتصال، ومنها عنوان IP المحلي. يبقى على الهاتف حتى تنسخه. لا يحوي كلمة المرور ولا رمز الربط ولا Account ID.")
        }
    }

    private var hostField: some View {
        TextField("عنوان IP لجهاز PS5", text: $model.host)
            .keyboardType(.numbersAndPunctuation)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
    }

    private var pairingSection: some View {
        Section {
            hostField
            TextField("PSN Account ID (Base64)", text: $model.accountID)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            Button("جلب Account ID بتسجيل الدخول إلى PlayStation") {
                Trail.begin("PlayStation sign-in")
                signingIn = true
            }
                .sheet(isPresented: $signingIn) {
                    PSNSignInSheet { accountID in
                        model.accountID = accountID
                        model.message = "تم جلب Account ID."
                    }
                }
            if !model.accountID.isEmpty {
                Button("امسح Account ID المحفوظ", role: .destructive) { model.accountID = "" }
            }
            TextField("رمز الربط (8 أرقام)", text: $model.pairingPin)
                .keyboardType(.numberPad)
            Button(model.pairing ? "جارٍ الربط…" : "اربط الجهاز") { model.pair() }
                .disabled(model.pairing)
        } header: {
            Text("ربط PS5")
        } footer: {
            Text("على PS5: الإعدادات ← النظام ← Remote Play، فعّله ثم اختر Link Device لتحصل على الرمز. الـ Account ID: استخدم زر تسجيل الدخول أو الصقه يدوياً. الزر يفتح صفحة Sony، بطريقة غير رسمية يستخدمها chiaki-ng ولا تعتمدها Sony. لا يحفظ التطبيق كلمة المرور ولا رموز الدخول. يُحفظ Account ID فقط، في Keychain على هذا الهاتف.")
        }
    }

    private var consoleSection: some View {
        Section(model.console?.nickname ?? "PS5") {
            hostField
            Button("أيقظ الجهاز") { model.wake() }
                .onAppear { Trail.note("paired console screen shown") }
            if model.link == .idle {
                Button("اتصل") { model.connect() }
            } else {
                Button("افصل", role: .destructive) { model.disconnect() }
            }
            if model.needsLoginPin {
                SecureField("رمز الدخول", text: $model.loginPin)
                    .keyboardType(.numberPad)
                Button("أرسل الرمز") { model.submitLoginPin() }
            }
            Button("انسَ هذا الجهاز", role: .destructive) { model.forget() }
        }
    }

    private var qualitySection: some View {
        Section("جودة البث (تُطبق عند الاتصال)") { // higher bitrate: less compression, needs a strong network
            Picker("الدقة", selection: $model.height) {
                Text("720p").tag(720)
                Text("1080p").tag(1080)
            }
            Picker("الإطارات", selection: $model.fps) {
                Text("30").tag(30)
                Text("60").tag(60)
            }
            Picker("معدل البت", selection: $model.bitrate) {
                Text("تلقائي").tag(0)
                Text("15 Mbps").tag(15000)
                Text("30 Mbps (مستحسن)").tag(30000)
                Text("50 Mbps").tag(50000)
                Text("100 Mbps (تجريبي)").tag(100000)
                Text("200 Mbps (تجريبي)").tag(200000)
            }
            if model.link == .streaming {
                streamStats
            }
            Text("الرقم المختار طلب من التطبيق، والبلايستيشن هو من يقرر كم يرسل. إذا لم يزد «الواصل فعلياً» فلن يزيد الوضوح. الأرقام العالية قد تقطّع البث أو تمنع الاتصال.")
                .font(.footnote)
            Toggle("HEVC (H.265)", isOn: $model.hevc)
            Toggle("HDR10 (تجريبي)", isOn: $model.hdr)
                .disabled(!model.hevc)
            if model.hdr && model.hevc {
                Text("هذا الخيار يطلب HDR من البلايستيشن؛ إن لم تستطع تفعيله هناك فأطفئه واستخدم «حوّل إلى HDR» بالأسفل. يظهر HDR على شاشة الآيفون (أو شاشة HDR)، والنظارة تعرضه محوّلاً إلى SDR. توليد الإطارات ومعالجة 4K و8K لا يعملان معه، وتعديل الألوان لا يُطبّق على صورة HDR.")
                    .font(.footnote)
            }
        }
    }

    private var streamStats: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let now = model.stats
            LabeledContent("الواصل فعلياً", value: now.mbps > 0 ? String(format: "%.1f Mbps", now.mbps) : "ينتظر القياس")
            LabeledContent("دقة الصورة الواصلة", value: now.width > 0 ? "\(now.width)×\(now.height)" : "ينتظر")
            LabeledContent("ضياع الشبكة", value: String(format: "%.1f%%", now.loss * 100))
            LabeledContent("صور ضاعت", value: "\(now.framesLost)")
        }
    }

    private var translationSection: some View {
        Section {
            Toggle("ترجمة نص اللعبة للعربي", isOn: $translator.enabled)
            if translator.enabled {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(translator.statusText).font(.footnote)
                }
                if !translator.english.isEmpty {
                    Text(translator.english)
                        .font(.footnote)
                        .environment(\.layoutDirection, .leftToRight)
                    Text(translator.arabic)
                }
                Picker("منطقة القراءة", selection: $translator.area) {
                    Text("الحوارات (أسفل الوسط)").tag(SubtitleTranslator.Area.subtitles)
                    Text("النصف السفلي كله").tag(SubtitleTranslator.Area.lowerHalf)
                }
                Toggle("قراءة سريعة (أسرع، وقد تكون أقل دقة)", isOn: $translator.quickReading)
                DisclosureGroup("أسماء وكلمات أضيفها") {
                    Text("سطر لكل اسم، مثل: Mendez = مينديز")
                        .font(.footnote)
                    TextEditor(text: $translator.ownNames)
                        .frame(minHeight: 100)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .environment(\.layoutDirection, .leftToRight)
                        .focused($editingNames)
                    if editingNames {
                        Button("تم (أغلق لوحة المفاتيح)") { editingNames = false }
                    }
                }
                Button("امسح الترجمات المحفوظة مؤقتاً", role: .destructive) { translator.forgetMemory() }
            }
            Toggle("سطر تجريبي لضبط المكان", isOn: $translator.showSample)
            fraction("حجم الخط", $translator.textSize, 0.025...0.09)
            fraction("الارتفاع عن أسفل الشاشة", $translator.lift, 0...0.8)
        } header: {
            Text("الترجمة (تجريبي)")
        } footer: {
            Text("شغّل الترجمة النصية (Subtitles) بالإنجليزي من إعدادات اللعبة. الآيفون يقرأ النص من الصورة ويترجمه على الجهاز، دون إرسال شيء لأي خدمة. أول مرة قد يطلب تنزيل اللغتين. ترجمة آلية قد تخطئ، خصوصاً بالعامية والأسماء، وتظهر بعد السطر الإنجليزي بقليل. تزيد الحرارة وقد تؤثر على توليد الإطارات. الترجمات تبقى بالذاكرة حتى تغلق التطبيق. أسماء شخصيات GTA VI الأساسية مضافة مسبقاً، ويمكنك إضافة غيرها.")
        }
    }

    private func fraction(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading) {
            LabeledContent(title, value: String(format: "%.1f%%", value.wrappedValue * 100))
            Slider(value: value, in: range)
                .environment(\.layoutDirection, .leftToRight)
        }
    }

    /// For values tuned near zero: most of the slider's travel is at the small end, and the
    /// buttons move one small step.
    private func fineFraction(_ title: String, _ value: Binding<Double>, upTo limit: Double) -> some View {
        let travel = Binding<Double>(get: { max(0, value.wrappedValue / limit).squareRoot() },
                                     set: { value.wrappedValue = limit * $0 * $0 })
        return VStack(alignment: .leading) {
            LabeledContent(title, value: String(format: "%.2f%%", value.wrappedValue * 100))
            Slider(value: travel, in: 0...1)
                .environment(\.layoutDirection, .leftToRight)
            Stepper("خطوة صغيرة", value: value, in: 0...limit, step: 0.0005)
        }
    }

    private var motionSection: some View {
        Section {
            Picker("توليد الإطارات", selection: $model.generatedFrames) {
                Text("متوقف").tag(0)
                Text("إطار واحد (×2)").tag(1)
                Text("3 إطارات (×4)").tag(3)
            }
            if model.generatedFrames == 3 && model.fps != 30 {
                Text("على بث 60 يصير الهدف 240 صورة بالثانية، والشاشة تعرض 120 كحد أقصى فتُسقط كل صورة ثانية: ترى تقريباً نتيجة «إطار واحد» مع حمل وحرارة أكثر.")
                    .font(.footnote)
                Button("اضبط البث على 30 (يُطبق عند الاتصال)") { model.fps = 30 }
            }
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.interpolator.statusText())
                    Text("الشاشة ترسم \(model.frames.drawsPerSecond) مرة بالثانية، منها صور جديدة: \(model.frames.shownPerSecond) (تشمل المكررة بالبث)")
                    Text("صور أُسقطت لتقليل التأخير: \(model.frames.droppedCount)")
                }
                .font(.footnote)
            }
        } header: {
            Text("الحركة (تجريبي)")
        } footer: {
            Text("نموذج Apple على الآيفون يولّد إطارات بين كل إطارين. للعبة 30 إطاراً مثل GTA VI: بث 30 مع «3 إطارات». للعبة 60: بث 60 مع «إطار واحد». يزيد التأخير على اليد (نحو 25 ms مع بث 30 أو 8 ms مع بث 60، فوق زمن التوليد)، وقد يظهر تشوّه حول الحركة السريعة والكتابة. إذا زاد «تخطّى» أو بقي الرسم قرب 60 فالجهاز أو الشاشة لا يلحقان. يحتاج iOS 26.")
        }
    }

    private var aiSection: some View {
        Section {
            Toggle("تكبير Apple الذكي: بث 720p إلى 1080p", isOn: $model.aiUpscale)
            if model.aiUpscale {
                if model.height != 720 {
                    Text("يعمل على بث 720p فقط. البث مضبوط الآن على \(model.height)p.").font(.footnote)
                    Button("اضبط البث على 720p (يُطبق عند الاتصال)") { model.height = 720 }
                }
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(model.upscaler.statusText()).font(.footnote)
                }
            }
        } header: {
            Text("تحسين بالذكاء الاصطناعي (تجريبي)")
        } footer: {
            Text("نموذج Apple للدقة الفائقة، يعمل على الآيفون ولا يرسل أي صورة خارجه. بث 720p يحمل تفاصيل أقل من 1080p، فقد لا يتفوق على بث 1080p العادي: قارن بنفسك وأبقِ الأوضح.")
        }
    }

    private var expandSection: some View {
        Section {
            Toggle("حوّل إلى HDR (دون إعداد على PS5)", isOn: $model.expandHDR)
            if model.expandHDR {
                VStack(alignment: .leading) {
                    LabeledContent("سطوع أفتح الأجزاء", value: String(format: "×%.1f", model.expandPeak))
                    Slider(value: $model.expandPeak, in: 1.5...5, step: 0.1)
                        .environment(\.layoutDirection, .leftToRight)
                }
                if model.displayText != nil && (model.displayHeadroom ?? 1) <= 1.5 {
                    Text("النظارة شاشة SDR فقط، فلن يظهر HDR عليها. يظهر على شاشة الآيفون حين لا تكون النظارة موصولة.")
                        .font(.footnote)
                }
            }
        } header: {
            Text("HDR محوّل من الصورة العادية (تجريبي)")
        } footer: {
            Text("ليس HDR من اللعبة: التطبيق يرفع سطوع الأجزاء الفاتحة على شاشة تدعم HDR. يعمل مع توليد الإطارات ومعالجة 4K و8K.")
        }
    }

    private var claritySection: some View {
        Section {
            Toggle("قسّم للمقارنة: اليسار أصلي، اليمين محسّن", isOn: $model.splitCompare)
            slider("الحدة", $model.color.sharpness, 0...2, 0.05)
            slider("وضوح التفاصيل", $model.clarity, 0...1.5, 0.05)
            Picker("معالجة ثم تصغير للشاشة", selection: $model.supersample) {
                Text("متوقف").tag(0)
                Text("4K").tag(4)
                Text("8K").tag(8)
            }
            if model.supersample > 0 {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(model.supersampleText.isEmpty ? "ينتظر الفيديو" : model.supersampleText)
                        .font(.footnote)
                }
            }
        } header: {
            Text("الوضوح (تجريبي)")
        } footer: {
            Text("«الحدة» و«وضوح التفاصيل» يغيّران مظهر صورة البث نفسها، ولا يضيفان دقة؛ القيم العالية تُظهر حبيبات وحوافاً زائدة. معالجة 4K أو 8K: مكبّر Apple (MetalFX) يكبّر ثم تُصغَّر الصورة إلى دقة شاشتك، وغالباً لا ترى فرقاً. لا شاشة هنا تعرض 4K أو 8K. ليست ذكاءً اصطناعياً. 8K تحسب أربعة أضعاف 4K: حرارة وبطارية أكثر، وقد ينقص عدد الصور بالثانية. تصغير الصورة في قسم الوهج الأزرق يقلل وضوحها.")
        }
    }

    private var colorSection: some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(ColorSettings.presets) { preset in
                        Button(preset.name) { model.color = preset.value }
                            .buttonStyle(.bordered)
                    }
                }
            }
            Toggle("اعرض الأصل للمقارنة", isOn: $model.showOriginal)
            DisclosureGroup("تعديل دقيق") {
                slider("السطوع (تعريض)", $model.color.exposure, -1...1, 0.05)
                slider("التباين", $model.color.contrast, 0.5...1.5, 0.01)
                slider("التشبّع", $model.color.saturation, 0...2, 0.02)
                slider("حيوية الألوان", $model.color.vibrance, -1...1, 0.05)
                slider("الحرارة", $model.color.temperature, -1...1, 0.05)
                slider("الصبغة", $model.color.tint, -1...1, 0.05)
                slider("الظلال", $model.color.shadows, -0.5...1, 0.05)
                slider("الإضاءات العالية", $model.color.highlights, -1...1, 0.05)
                slider("غاما", $model.color.gamma, 0.7...1.4, 0.01)
                slider("مستوى الأسود", $model.color.black, 0...0.1, 0.002)
                slider("قناة الأحمر", $model.color.gainR, 0.7...1.3, 0.01)
                slider("قناة الأخضر", $model.color.gainG, 0.7...1.3, 0.01)
                slider("قناة الأزرق", $model.color.gainB, 0.7...1.3, 0.01)
                slider("تدوير اللون (درجة)", $model.color.hue, -180...180, 1)
            }
        } header: {
            Text("الصورة والألوان")
        } footer: {
            Text("تُطبّق على الصورة التي يرسمها التطبيق. التكبير يعمل فقط عندما تكون الشاشة أكبر من دقة البث.")
        }
    }

    private var correctionSection: some View {
        Section {
            Toggle("نمط المعايرة على النظارة", isOn: $model.showPattern)
            slider("أحمر أفقي", $model.correction.redX, -4...4, 0.1)
            slider("أحمر عمودي", $model.correction.redY, -4...4, 0.1)
            slider("أزرق أفقي", $model.correction.blueX, -4...4, 0.1)
            slider("أزرق عمودي", $model.correction.blueY, -4...4, 0.1)
            slider("أحمر شعاعي", $model.correction.redRadial, -4...4, 0.1)
            slider("أزرق شعاعي", $model.correction.blueRadial, -4...4, 0.1)
            Text("ضبط منفصل لكل جهة. اختر الجهة:")
                .font(.footnote)
            Picker("الجهة", selection: $side) {
                Text("فوق").tag(0)
                Text("تحت").tag(1)
                Text("يمين").tag(3)
                Text("يسار").tag(2)
            }
            .pickerStyle(.segmented)
            sideSlider("أحمر أفقي (هذه الجهة)", \.redX)
            sideSlider("أحمر عمودي (هذه الجهة)", \.redY)
            sideSlider("أزرق أفقي (هذه الجهة)", \.blueX)
            sideSlider("أزرق عمودي (هذه الجهة)", \.blueY)
            Button("صفّر هذه الجهة") { model.sides[keyPath: sidePath] = SideShift() }
            Button("صفّر كل القيم", role: .destructive) {
                model.correction = CorrectionSettings()
                model.sides = SideCorrection()
            }
        } header: {
            Text("تصحيح الانحراف اللوني على النظارة (بالبكسل)")
        } footer: {
            Text("يدوي: التطبيق لا يرى ما تراه عينك. شغّل النمط، انظر إلى خطوط الوسط واضبط الأفقي والعمودي حتى تختفي الحواف الملونة، ثم انظر إلى الأطراف واضبط الشعاعي. إذا بقي لون عند جهة معينة، اخترها واضبط قيمها وحدها: لا تغيّر الجهة المقابلة ولا وسط الصورة.")
        }
    }

    private var sidePath: WritableKeyPath<SideCorrection, SideShift> {
        switch side {
        case 0: return \.top
        case 1: return \.bottom
        case 2: return \.left
        default: return \.right
        }
    }

    private func sideSlider(_ title: String, _ field: WritableKeyPath<SideShift, Float>) -> some View {
        let path = sidePath.appending(path: field)
        let value = Binding<Float>(get: { model.sides[keyPath: path] },
                                   set: { model.sides[keyPath: path] = $0 })
        return slider(title, value, -6...6, 0.1)
    }

    private var glowSection: some View {
        Section {
            fraction("قوة التخفيف يمين ويسار", $model.edgeBlueSides, 0...3)
            fineFraction("عرض الشريط يمين ويسار", $model.edgeWidthSides, upTo: 0.2)
            fraction("قوة التخفيف فوق وتحت", $model.edgeBlue, 0...3)
            fineFraction("عرض الشريط فوق وتحت", $model.edgeWidth, upTo: 0.2)
            fraction("تصغير الصورة (إطار أسود حولها)", $model.pictureShrink, 0...0.15)
            Button("ألغِ التخفيف والتصغير") {
                model.edgeBlue = 0
                model.edgeBlueSides = 0
                model.pictureShrink = 0
            }
        } header: {
            Text("الوهج الأزرق (تجريبي، على النظارة)")
        } footer: {
            Text("التخفيف يقلل الأزرق قرب حواف الصورة، وقد يميل لونها هناك إلى الأصفر. القوة فوق 100% تُدخل الإزالة الكاملة أعمق داخل الشريط. التصغير يبعدها عن أطراف العدسة، وتخسر قليلاً من الحجم والحدة. إذا كان الوهج من العدسات نفسها فقد يخف ولا يزول. «اعرض الأصل للمقارنة» يلغي التخفيف والتصغير مؤقتاً.")
        }
    }

    private var capabilitySection: some View {
        Section {
            Button("انسخ تقرير قدرات الآيفون") {
                UIPasteboard.general.string = BPCapabilityReport()
                    + "phone screen max Hz: \(UIScreen.main.maximumFramesPerSecond)\n"
                    + "external screen: \(model.displayText ?? "not connected")\n"
                    + "phone HDR headroom: \(Double(UIScreen.main.potentialEDRHeadroom))\n"
                    + "external HDR headroom: \(model.displayHeadroom.map { String($0) } ?? "not connected")\n"
                model.message = "نُسخ التقرير. الصقه في المحادثة."
            }
        } header: {
            Text("الذكاء الاصطناعي")
        } footer: {
            Text("يسأل النظام عمّا يدعمه جهازك من تكبير ذكي وتوليد إطارات، وعمّا تعلنه الشاشات عن HDR، دون تشغيل شيء. وصّل النظارة قبل النسخ.")
        }
    }

    private func slider(_ title: String, _ value: Binding<Float>,
                        _ range: ClosedRange<Float>, _ step: Float) -> some View {
        VStack(alignment: .leading) {
            LabeledContent(title, value: String(format: step < 0.01 ? "%+.3f" : "%+.2f", value.wrappedValue))
            Slider(value: value, in: range, step: step)
                .environment(\.layoutDirection, .leftToRight)
        }
    }

    private var logSection: some View {
        Section("السجل") {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                LabeledContent("إطارات مفكوكة", value: "\(model.frames.decodedCount)")
            }
            DisclosureGroup("آخر الرسائل") {
                Text(model.logLines.suffix(40).joined(separator: "\n"))
                    .font(.caption2.monospaced())
                    .textSelection(.enabled)
                    .environment(\.layoutDirection, .leftToRight)
            }
        }
    }

    private var aboutSection: some View {
        Section("الرخصة") {
            Text("يعتمد على مكتبة chiaki-ng. التطبيق مرخص AGPL v3 مع استثناء OpenSSL، ومن يحصل على نسخة له حق الحصول على الكود المصدري من موزّعها. غير تابع لـ Sony أو VITURE.")
                .font(.footnote)
            Link("chiaki-ng", destination: URL(string: "https://github.com/streetpea/chiaki-ng")!)
        }
    }
}

/// Shows the stream on the phone when no glasses are connected.
struct PhonePreview: UIViewRepresentable {
    let model: AppModel

    final class Coordinator {
        var renderer: VideoRenderer?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: RenderCore.shared?.device)
        view.colorPixelFormat = RenderCore.outputFormat
        view.preferredFramesPerSecond = UIScreen.main.maximumFramesPerSecond
        if let core = RenderCore.shared {
            let renderer = VideoRenderer(core: core, model: model, applyCorrection: false)
            context.coordinator.renderer = renderer
            view.delegate = renderer
        }
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {}
}
