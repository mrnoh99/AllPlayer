import SwiftUI

/// 설정 화면의 'Apple Music 리모컨' 구역: 아이폰 AllPlayerRemote 가 Apple Music 을 조작하는 연결 상태.
struct AppleMusicSection: View {
    @EnvironmentObject private var host: AppleMusicHost
    @State private var codeDraft = ""

    var body: some View {
        Section("Apple Music remote") {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(host.multipeer.isConnected ? "Remote connected" : "Waiting for remote")
                    Text(host.multipeer.isConnected
                         ? (host.multipeer.transportName.isEmpty ? host.multipeer.statusDetail : host.multipeer.transportName)
                         : host.multipeer.statusDetail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Circle()
                    .fill(host.multipeer.isConnected ? Color.green : Color.orange)
                    .frame(width: 10, height: 10)
            }
            Picker("Music app", selection: Binding(get: { host.musicSource },
                                                    set: { host.selectMusicSource($0) })) {
                ForEach(MusicAppSource.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            HStack {
                Text("Pairing code")
                TextField("optional", text: $codeDraft)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.numberPad)
                    .onSubmit { host.setPairingCode(codeDraft) }
            }
            Text("Apple Music plays through the system music player, so its sample rate is chosen by iOS. Starting a file stops Apple Music, and starting Apple Music from the remote stops file playback.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .onAppear { codeDraft = host.pairingCode }
    }
}
