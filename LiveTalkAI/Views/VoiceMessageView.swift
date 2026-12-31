import SwiftUI

/// 💬 음성 메시지 듣기: 채팅 앱의 음성 메시지를 번역하고 원문을 복사해 둠
struct VoiceMessageView: View {
    @ObservedObject var vm = VoiceMessage.shared
    @Environment(\.dismiss) private var dismiss
    @State private var copied: UUID?
    @State private var selecting = false
    @State private var selected = Set<UUID>()
    @State private var confirmAll = false

    private func row(_ it: VoiceMessage.Item) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if selecting {
                Image(systemName: selected.contains(it.id) ? "checkmark.circle.fill" : "circle")
                    .font(.title3).foregroundStyle(selected.contains(it.id) ? Color.purple : Color.secondary)
                    .padding(.top, 2)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(it.translated.isEmpty ? "(번역 없음)" : it.translated).font(.body.weight(.semibold))
                Text((it.language.isEmpty ? "" : "[\(it.language)] ") + it.original)
                    .font(.subheadline).foregroundStyle(.secondary)
                HStack {
                    Text(it.date.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    if !selecting {
                        Text(copied == it.id ? "✓ 복사했어요" : "눌러서 원문 복사").font(.caption2).foregroundStyle(.purple)
                    }
                }
            }
            if it.file != nil && !selecting {
                Button { vm.play(it) } label: {
                    Image(systemName: vm.playingID == it.id ? "stop.circle.fill" : "play.circle.fill")
                        .font(.system(size: 34)).foregroundStyle(Color.purple)
                }
                .buttonStyle(.borderless)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if selecting {
                if selected.contains(it.id) { selected.remove(it.id) } else { selected.insert(it.id) }
            } else {
                UIPasteboard.general.string = it.original; copied = it.id
            }
        }
    }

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
                    Text("소리 듣기: \(AudioTranscriber.engineName)" + (AudioTranscriber.engine == nil ? " (상대 언어로만 알아들어요)" : " · 언어 자동 감지"))
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("번역을 알림(팝업)으로도 보기", isOn: $vm.showNotice).font(.subheadline)
                    if !vm.status.isEmpty {
                        Text(vm.status).font(.footnote).foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("시작한 뒤 탠덤·헬로톡으로 가서 음성 메시지를 재생하세요. 말이 끝나면 원문이 복사되고 번역은 이 목록에 남아요. 그다음 Morago 키보드의 '복사한 상대 메시지 번역 · 답장 추천'을 누르면 돼요.")
                }

                if !vm.items.isEmpty {
                    Section {
                        ForEach(vm.items) { it in row(it) }
                            .onDelete { idx in vm.delete(Set(idx.map { vm.items[$0].id })) }
                    } header: {
                        HStack {
                            Text("번역한 음성 메시지 (\(vm.items.count))")
                            Spacer()
                            Button(selecting ? "완료" : "선택") { selecting.toggle(); selected.removeAll() }
                                .font(.subheadline)
                        }
                    } footer: {
                        Text("왼쪽으로 밀면 하나씩 지울 수 있어요. 음성은 이 아이폰에만 저장돼요.")
                    }
                    Section {
                        if selecting {
                            Button("선택한 \(selected.count)개 지우기", role: .destructive) {
                                vm.delete(selected); selected.removeAll(); selecting = false
                            }
                            .disabled(selected.isEmpty)
                        }
                        Button("전체 지우기", role: .destructive) { confirmAll = true }
                    }
                }
            }
            .confirmationDialog("음성 메시지 \(vm.items.count)개를 모두 지울까요?", isPresented: $confirmAll, titleVisibility: .visible) {
                Button("전체 지우기", role: .destructive) { vm.deleteAll(); selecting = false; selected.removeAll() }
                Button("취소", role: .cancel) {}
            } message: { Text("저장한 음성도 함께 지워지고 되돌릴 수 없어요.") }
            .navigationTitle("음성 메시지 듣기")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("닫기") { dismiss() } } }
        }
    }
}
