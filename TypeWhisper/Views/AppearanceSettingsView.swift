import SwiftUI
import TypeWhisperPluginSDK

/// Menu bar and Dock presence plus the dictation indicator. While this page is
/// open the real indicator runs on screen as a live preview, so every change
/// is visible in the actual rendering.
struct AppearanceSettingsView: View {
    private enum AppVisibilityMode: String, CaseIterable {
        case menuBar
        case dock
        case dockWhileWindowOpen
    }

    @AppStorage(UserDefaultsKeys.showMenuBarIcon) private var showMenuBarIcon = true
    @AppStorage(UserDefaultsKeys.dockIconBehaviorWhenMenuBarHidden) private var dockIconBehaviorRawValue = DockIconBehavior.keepVisible.rawValue
    @ObservedObject private var pluginManager = PluginManager.shared
    @ObservedObject private var dictation = DictationViewModel.shared

    private var supportsTranscriptPreview: Bool {
        dictation.indicatorStyle.supportsTranscriptPreview
    }

    private var supportsPositionSelection: Bool {
        dictation.indicatorStyle == .overlay || dictation.indicatorStyle == .minimal
    }

    private var previewEngineOptions: [TranscriptionEnginePlugin] {
        pluginManager.transcriptionEngines
    }

    private var dockIconBehavior: DockIconBehavior {
        get { DockIconBehavior(rawValue: dockIconBehaviorRawValue) ?? .keepVisible }
        nonmutating set { dockIconBehaviorRawValue = newValue.rawValue }
    }

    private var appVisibilityMode: AppVisibilityMode {
        get {
            if showMenuBarIcon {
                return .menuBar
            }

            return dockIconBehavior == .keepVisible ? .dock : .dockWhileWindowOpen
        }
        nonmutating set {
            switch newValue {
            case .menuBar:
                showMenuBarIcon = true
                dockIconBehavior = .keepVisible
            case .dock:
                showMenuBarIcon = false
                dockIconBehavior = .keepVisible
            case .dockWhileWindowOpen:
                showMenuBarIcon = false
                dockIconBehavior = .onlyWhileWindowOpen
            }
        }
    }

    private var appVisibilityDescription: LocalizedStringKey {
        switch appVisibilityMode {
        case .menuBar:
            "TypeWhisper stays in the menu bar and hides its Dock icon while no window is open."
        case .dock:
            "TypeWhisper stays accessible via the Dock icon."
        case .dockWhileWindowOpen:
            "TypeWhisper hides both icons until a window opens. To reopen Settings later, launch TypeWhisper from Spotlight or the Applications folder."
        }
    }

    private var indicatorTranscriptPreviewSliderValue: Binding<Double> {
        Binding(
            get: { Double(dictation.indicatorTranscriptPreviewFontSizeOffset) },
            set: { dictation.indicatorTranscriptPreviewFontSizeOffset = Int($0.rounded()) }
        )
    }

    private var indicatorTranscriptPreviewSizeLabel: String {
        "\(Int(dictation.indicatorTranscriptPreviewFontSize(for: dictation.indicatorStyle))) pt"
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsPageHeader(String(localized: "Appearance"))
            Divider()

            Form {
                Section(String(localized: "Indicator")) {
                    Label {
                        Text(String(localized: "While this page is open, the indicator runs as a live preview on your screen."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } icon: {
                        Image(systemName: "eye")
                            .foregroundStyle(.secondary)
                    }

                    IndicatorStylePicker()
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)

                    if dictation.indicatorStyle == .balancedRim {
                        LabeledContent(localizedAppText("Rim thickness", de: "Randstärke", ja: "縁の太さ", zh: "边缘厚度", es: "Grosor del borde", ru: "Толщина рамки")) {
                            HStack(spacing: 12) {
                                Slider(value: $dictation.balancedRimThickness, in: BalancedRimGeometry.thicknessRange, step: 1)
                                    .frame(width: 180)
                                Text(verbatim: "\(Int(dictation.balancedRimThickness)) pt")
                                    .font(.system(.body, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 54, alignment: .trailing)
                            }
                        }
                        LabeledContent(localizedAppText("Corner radius", de: "Eckenradius", ja: "角の半径", zh: "圆角半径", es: "Radio de esquina", ru: "Радиус углов")) {
                            HStack(spacing: 12) {
                                Slider(value: $dictation.balancedRimCornerRadius, in: BalancedRimGeometry.radiusRange, step: 1)
                                    .frame(width: 180)
                                Text(verbatim: "\(Int(dictation.balancedRimCornerRadius)) pt")
                                    .font(.system(.body, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 54, alignment: .trailing)
                            }
                        }
                        Button(localizedAppText("Reset rim geometry", de: "Randgeometrie zurücksetzen", ja: "縁の形状をリセット", zh: "重置边缘形状", es: "Restablecer geometría del borde", ru: "Сбросить геометрию рамки")) {
                            dictation.balancedRimThickness = BalancedRimGeometry.defaultThickness
                            dictation.balancedRimCornerRadius = BalancedRimGeometry.defaultRadius
                        }
                    } else {
                        IndicatorThemePicker()
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }

                    if dictation.indicatorStyle == .notch, dictation.indicatorTheme != .classic {
                        Text(String(localized: "The notch itself stays black. The theme applies to the area that expands below it."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if dictation.indicatorStyle != .balancedRim, dictation.indicatorTheme == .glass {
                        Text(String(localized: "Glass follows your system appearance and uses Liquid Glass on macOS 26. Earlier versions show a translucent material."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if supportsTranscriptPreview {
                        Toggle(String(localized: "Show live transcript preview"), isOn: $dictation.indicatorTranscriptPreviewEnabled)

                        Picker(String(localized: "Live preview engine"), selection: $dictation.livePreviewEngineId) {
                            Text(String(localized: "Match dictation engine")).tag(nil as String?)
                            Divider()
                            ForEach(previewEngineOptions, id: \.providerId) { engine in
                                EngineNameLabel(
                                    engine: engine,
                                    note: dictation.canUseEngineForPreview(engine) ? nil : String(localized: "not ready")
                                )
                                .tag(engine.providerId as String?)
                                .disabled(!dictation.canUseEngineForPreview(engine))
                            }
                        }
                        .disabled(!dictation.indicatorTranscriptPreviewEnabled)

                        if dictation.indicatorTranscriptPreviewEnabled, dictation.livePreviewEngineId != nil {
                            Text(String(localized: "The live preview runs on this engine while the final transcription still uses your dictation engine. A fast local engine avoids extra network requests while you speak."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else if dictation.indicatorTranscriptPreviewEnabled,
                                  dictation.livePreviewUsesLocalEngineInsteadOfDictationEngine {
                            Text(String(localized: "Your dictation engine has no live stream. So that your audio is not uploaded again every few seconds, the preview uses a loaded local engine for your language, such as Apple Speech. Without one, no preview is shown."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        LabeledContent(String(localized: "Live transcript size")) {
                            HStack(spacing: 12) {
                                Slider(value: indicatorTranscriptPreviewSliderValue, in: 0...8, step: 1)
                                    .frame(width: 180)

                                Text(verbatim: indicatorTranscriptPreviewSizeLabel)
                                    .font(.system(.body, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 54, alignment: .trailing)
                            }
                        }
                        .disabled(!dictation.indicatorTranscriptPreviewEnabled)

                        if !dictation.indicatorTranscriptPreviewEnabled {
                            Text(String(localized: "When disabled, TypeWhisper skips live transcript requests for the indicator and only runs the final transcription after you stop recording."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Picker(String(localized: "Visibility"), selection: $dictation.notchIndicatorVisibility) {
                        Text(String(localized: "Always visible")).tag(NotchIndicatorVisibility.always)
                        Text(String(localized: "Only during activity")).tag(NotchIndicatorVisibility.duringActivity)
                        Text(String(localized: "Never")).tag(NotchIndicatorVisibility.never)
                    }

                    if dictation.notchIndicatorVisibility == .never {
                        Text(String(localized: "Errors still appear briefly so you can react to them."))
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        // Both visual cues are off by choice; say so instead of overriding it.
                        if !showMenuBarIcon {
                            Label {
                                Text(String(localized: "The menu bar icon is hidden too, so nothing on screen shows that a recording is running."))
                            } icon: {
                                Image(systemName: "eye.slash")
                                    .accessibilityHidden(true)
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }

                    Picker(String(localized: "Display"), selection: $dictation.notchIndicatorDisplay) {
                        Text(String(localized: "Active Screen")).tag(NotchIndicatorDisplay.activeScreen)
                        Text(String(localized: "Primary Screen")).tag(NotchIndicatorDisplay.primaryScreen)
                        Text(String(localized: "Built-in Display")).tag(NotchIndicatorDisplay.builtInScreen)
                    }

                    if supportsPositionSelection {
                        Picker(String(localized: "Position"), selection: $dictation.overlayPosition) {
                            Text(String(localized: "Top")).tag(OverlayPosition.top)
                            Text(String(localized: "Bottom")).tag(OverlayPosition.bottom)
                        }
                    }

                    if dictation.indicatorStyle != .minimal && dictation.indicatorStyle != .balancedRim {
                        Picker(String(localized: "Left Side"), selection: $dictation.notchIndicatorLeftContent) {
                            notchContentPickerOptions
                        }
                    }

                    if dictation.indicatorStyle != .balancedRim {
                        Picker(String(localized: "Right Side"), selection: $dictation.notchIndicatorRightContent) {
                            notchContentPickerOptions
                        }
                    }

                    if NotchIndicatorContent.showsModel(
                        style: dictation.indicatorStyle,
                        left: dictation.notchIndicatorLeftContent,
                        right: dictation.notchIndicatorRightContent
                    ) {
                        Text(String(localized: "During a dictation, click the model to choose the model for the next dictation."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if dictation.indicatorStyle == .notch {
                        Text(String(localized: "The notch indicator extends the MacBook notch area to show recording status."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if dictation.indicatorStyle == .balancedRim {
                        Text(localizedAppText("The rim follows the full display during dictation. Blue means speaking, yellow silence, green insertion, and red error. Recorder controls and actionable messages still use a floating overlay. The rim stays hidden when idle.", de: "Der Rand folgt beim Diktieren dem gesamten Bildschirm. Blau bedeutet Sprechen, Gelb Stille, Grün Einfügen und Rot Fehler. Aufnahmebedienelemente und Meldungen bleiben im Overlay. Im Leerlauf ist der Rand verborgen.", ja: "音声入力中は画面の外周が光ります。青は発話、黄は無音、緑は挿入、赤はエラーです。操作や通知はフローティング表示のままで、待機中は縁を非表示にします。", zh: "听写时边缘环绕整个显示屏。蓝色表示说话，黄色表示静音，绿色表示插入，红色表示错误。录音控件及可操作消息仍使用浮动提示。空闲时隐藏边缘。", es: "El borde sigue toda la pantalla al dictar. Azul al hablar, amarillo en silencio, verde al insertar y rojo en caso de error. Los controles y mensajes interactivos mantienen la superposición flotante. El borde se oculta en reposo.", ru: "При диктовке рамка охватывает весь экран. Синий — речь, жёлтый — тишина, зелёный — вставка, красный — ошибка. Управление записью и интерактивные сообщения остаются во всплывающей панели. В покое рамка скрыта."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if dictation.indicatorStyle == .minimal {
                        Text(String(localized: "The indicator style is a compact power-user indicator that only shows status, errors, and action feedback."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(String(localized: "The overlay indicator appears as a floating pill on the screen."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Toggle(
                        String(localized: "Show indicator in screen recordings and screen shares"),
                        isOn: $dictation.indicatorVisibleInScreenCaptures
                    )

                    Text(String(localized: "Turn this off to hide the indicator from supported capture apps while keeping it visible on your display."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section(String(localized: "Menu Bar & Dock")) {
                    Picker(String(localized: "App visibility"), selection: Binding(
                        get: { appVisibilityMode },
                        set: { appVisibilityMode = $0 }
                    )) {
                        Text(String(localized: "Menu bar icon")).tag(AppVisibilityMode.menuBar)
                        Text(String(localized: "Dock icon")).tag(AppVisibilityMode.dock)
                        Text(String(localized: "Dock icon only while a window is open")).tag(AppVisibilityMode.dockWhileWindowOpen)
                    }

                    Text(appVisibilityDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .padding(.horizontal, SettingsLayoutMetrics.pagePadding)
            .padding(.bottom, SettingsLayoutMetrics.pagePadding)
        }
        .frame(minWidth: 500, minHeight: 300)
    }

    @ViewBuilder
    private var notchContentPickerOptions: some View {
        Text(String(localized: "Recording Indicator")).tag(NotchIndicatorContent.indicator)
        Text(String(localized: "Timer")).tag(NotchIndicatorContent.timer)
        Text(String(localized: "Waveform")).tag(NotchIndicatorContent.waveform)
        Text(localizedAppText("Workflow", de: "Workflow")).tag(NotchIndicatorContent.profile)
        Text(String(localized: "Model")).tag(NotchIndicatorContent.model)
        Text(String(localized: "None")).tag(NotchIndicatorContent.none)
    }
}
