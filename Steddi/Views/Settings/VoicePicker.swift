import SwiftUI

struct VoicePicker: View {
    @AppStorage(VoiceGuidanceService.voiceKey) private var savedVoiceID: String = VoiceOption.ava.rawValue
    /// Nil until the phone's voices are known.
    @State private var installed: [VoiceOption]?
    @State private var fallbackName: String?

    var body: some View {
        Group {
            switch installed {
            case nil:
                LabeledContent("Voice", value: VoiceOption(rawValue: savedVoiceID)?.displayName ?? "")
            case let options? where options.isEmpty:
                LabeledContent("Voice", value: "System default")
            case let options? where options.count == 1:
                LabeledContent("Voice", value: options[0].displayName)
            case let options?:
                Picker("Voice", selection: selection(among: options)) {
                    ForEach(options) { option in
                        Text(option.displayName).tag(option.rawValue)
                    }
                    if heard(among: options) == nil {
                        Text(fallbackName ?? "System default").tag(savedVoiceID)
                    }
                }
            }
        }
        .task {
            let saved = VoiceOption(rawValue: savedVoiceID) ?? .ava
            let found = await SystemVoices.installed(saved: saved)
            fallbackName = found.fallbackName
            installed = found.options
        }
    }

    /// The listed voice the driver hears: the saved one, or the one that stands in for it.
    private func heard(among options: [VoiceOption]) -> VoiceOption? {
        options.first { $0.rawValue == savedVoiceID } ?? options.first { $0.displayName == fallbackName }
    }

    private func selection(among options: [VoiceOption]) -> Binding<String> {
        Binding(
            get: { heard(among: options)?.rawValue ?? savedVoiceID },
            set: { id in
                guard let option = VoiceOption(rawValue: id), options.contains(option) else { return }
                VoiceGuidanceService.shared.tryOut(option)
            }
        )
    }
}
