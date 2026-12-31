import SwiftUI

/// 💬 음성 메시지 듣기: 채팅 앱의 음성 메시지를 번역하고 원문을 복사해 둠
struct VoiceMessageView: View {
    @ObservedObject var vm = VoiceMessage.shared
    @Environment(\.dismiss) private var dismiss
    @State private var copied: UUID?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if vm.running {
                        HStack(spacing: 10) {
                            Circle().fill(vm.hearing ? Color.green : Color.purple.opacity(0.4)).frame(width: 12, height: 12)
                            Text(vm.mode == .mic ? "🎤 스피커 모드로 듣는 중" : "🎧 이어폰 모드로 듣는 중").font(.headline)
                            Spacer()
                            Button("멈추기", role: .destructive) { vm.stop() }.buttonStyle(.bordered)
                        }
                        // 소리 신호 표시 (안 들어오면 원인을 알 수 있게)
                        HStack(spacing: 8) {
                            Text(vm.mode == .broadcast ? (vm.connected ? "화면 기록 연결됨" : "화면 기록 연결 안 됨") : "마이크 켜짐")
                                .font(.caption).foregroundStyle(vm.mode == .broadcast && !vm.connected ? Color.orange : Color.secondary)
                            Spacer()
                            Text(vm.signal ? "소리 신호 받는 중" : "소리 신호 없음").font(.caption)
                                .foregroundStyle(vm.signal ? Color.green : Color.orange)
                            ProgressView(value: Double(min(1, vm.level * 12))).frame(width: 60)
                        }
                        if vm.mode == .broadcast && !vm.connected {
                            HStack {
                                BroadcastPicker().frame(width: 56, height: 56)
                                    .background(Color.purple.opacity(0.12), in: Circle())
                                Text("동그란 버튼 → 'Morago 자막' 확인 → **방송 시작**").font(.subheadline)
                            }
                        }
                    } else {
                        Button { vm.start(.mic) } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("스피커로 재생할 때").font(.headline)
                                    Text("버튼만 누르면 끝 · 아이폰 마이크로 들어요").font(.caption).foregroundStyle(.secondary)
                                }
                            } icon: { Image(systemName: "speaker.wave.2.fill") }
                        }
                        Button { vm.start(.broadcast) } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("이어폰으로 들을 때").font(.headline)
                                    Text("화면 기록을 한 번 켜 두면 앱 소리를 그대로 받아요").font(.caption).foregroundStyle(.secondary)
                                }
                            } icon: { Image(systemName: "headphones") }
                        }
                    }
                    if !vm.status.isEmpty {
                        Text(vm.status).font(.footnote).foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("시작한 뒤 탠덤·헬로톡으로 가서 음성 메시지를 재생하세요. 말이 끝나면 알림으로 번역이 뜨고 원문이 복사돼요. 그다음 Morago 키보드의 '복사한 상대 메시지 번역 · 답장 추천'을 누르면 돼요.")
                }

                if !vm.items.isEmpty {
                    Section("번역한 음성 메시지") {
                        ForEach(vm.items) { it in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(it.translated.isEmpty ? "(번역 없음)" : it.translated).font(.body.weight(.semibold))
                                Text((it.language.isEmpty ? "" : "[\(it.language)] ") + it.original)
                                    .font(.subheadline).foregroundStyle(.secondary)
                                Text(copied == it.id ? "✓ 복사했어요" : "눌러서 원문 복사")
                                    .font(.caption2).foregroundStyle(.purple)
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { UIPasteboard.general.string = it.original; copied = it.id }
                        }
                        Button("목록 지우기", role: .destructive) { vm.items.removeAll() }
                    }
                }
            }
            .navigationTitle("음성 메시지 듣기")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("닫기") { dismiss() } } }
        }
    }
}
