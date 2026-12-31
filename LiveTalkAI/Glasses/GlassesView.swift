import SwiftUI

/// 🕶 AI 안경 연결 화면 (AI 대화에서 열기)
struct GlassesView: View {
    @ObservedObject var g = GlassesManager.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if g.connected {
                        HStack {
                            Image(systemName: "eyeglasses").font(.title2).foregroundStyle(.purple)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(g.name.isEmpty ? "안경" : g.name).font(.headline)
                                Text(g.battery.map { "배터리 \($0)%" + (g.charging ? " · 충전 중" : "") } ?? "배터리 확인 중…")
                                    .font(.caption).foregroundStyle(.secondary)
                                if !g.versions.isEmpty { Text(g.versions).font(.caption2).foregroundStyle(.secondary) }
                            }
                            Spacer()
                            Text("연결됨").font(.caption.bold()).foregroundStyle(.green)
                        }
                        Button("정보 새로 읽기") { g.refreshInfo() }
                        Button("진단 (기록에 결과가 남아요)") { g.diagnose() }
                        Button("연결 끊기", role: .destructive) { g.disconnect() }
                    } else {
                        Button {
                            g.scanning ? g.stopScan() : g.scan()
                        } label: {
                            HStack {
                                Label(g.scanning ? "찾는 중… (누르면 멈춤)" : "안경 찾기", systemImage: "dot.radiowaves.left.and.right")
                                if g.scanning || g.connecting { Spacer(); ProgressView() }
                            }
                        }
                        ForEach(g.found) { f in
                            Button { g.connect(f) } label: {
                                HStack {
                                    Image(systemName: "eyeglasses")
                                    Text(f.name).foregroundStyle(.primary)
                                    Spacer()
                                    Text("\(f.rssi)").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } header: { Text("안경 연결") } footer: {
                    Text("HeyCyan 앱은 꺼 두세요(두 앱이 동시에 연결하면 끊겨요). 안경 소리(마이크·스피커)는 아이폰 블루투스 설정에서 따로 연결돼 있어야 해요.")
                }

                Section {
                    Button { g.takeAIPhoto() } label: {
                        HStack {
                            Label("AI 사진 → 대화에 넣기", systemImage: "camera.viewfinder")
                            if g.waitingPhoto {
                                Spacer()
                                if g.progress > 0 { ProgressView(value: g.progress).frame(width: 70) } else { ProgressView() }
                            }
                        }
                    }
                    .disabled(!g.connected)
                    Button { g.takePhoto() } label: { Label("사진 찍기 (안경에 저장)", systemImage: "camera") }
                        .disabled(!g.connected)
                    if g.sessionActive { Text("🟣 AI 대화 중 · 지금 누르면 바로 찍어요").font(.caption).foregroundStyle(.purple) }
                    if let img = g.lastImage {
                        Image(uiImage: img).resizable().scaledToFit().frame(maxHeight: 200)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                } header: { Text("카메라 시험") } footer: {
                    Text("안경은 'AI 대화 중'일 때만 사진을 보내 줘요. 'AI 사진'을 누른 뒤 안경에 \"Hey Cyan\"이라고 말하면 바로 찍어서 대화에 넣어요. AI 대화 화면에서 \"Hey Cyan, 이거 뭐야?\"처럼 물으면 알아서 찍어 같이 물어봐요.")
                }

                Section("기록") {
                    if g.log.isEmpty { Text("기록 없음").foregroundStyle(.secondary) }
                    ForEach(Array(g.log.enumerated()), id: \.offset) { _, l in Text(l).font(.caption.monospaced()) }
                }
            }
            .navigationTitle("AI 안경")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("닫기") { dismiss() } } }
            .onAppear { g.setUp(); if !g.connected && g.found.isEmpty { g.scan() } }
        }
    }
}
