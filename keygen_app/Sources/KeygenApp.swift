import SwiftUI
import UIKit

@main
struct BotWKeygenApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView().preferredColorScheme(.dark)
        }
    }
}

struct IssueRecord: Codable, Identifiable {
    var id: UUID = UUID()
    var code: String
    var token: String
    var at: Date = Date()
}

final class HistoryStore: ObservableObject {
    @Published private(set) var records: [IssueRecord] = []
    private let key = "botw.keygen.history.v1"

    init() { load() }

    func load() {
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([IssueRecord].self, from: data) else { return }
        records = list
    }

    func add(code: String, token: String) {
        records.insert(IssueRecord(code: code, token: token), at: 0)
        if records.count > 30 { records = Array(records.prefix(30)) }
        persist()
    }

    func removeAll() {
        records = []
        UserDefaults.standard.removeObject(forKey: key)
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

struct ContentView: View {
    @StateObject private var store = HistoryStore()
    @State private var input = ""
    @State private var output = ""
    @State private var status = ""
    @State private var isError = false
    @State private var signer: KeygenSigner?
    @State private var keyProblem = ""
    @FocusState private var inputFocused: Bool

    private var publicKeyHex: String { signer?.publicKeyHex ?? "" }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("XXXX-XXXX-XXXX-XXXX", text: $input)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled(true)
                        .keyboardType(.asciiCapable)
                        .font(.system(.body, design: .monospaced))
                        .focused($inputFocused)
                    HStack {
                        Button {
                            if let s = UIPasteboard.general.string { input = s }
                        } label: { Label("从剪贴板粘贴", systemImage: "doc.on.clipboard") }
                        Spacer()
                        Button(role: .destructive) {
                            input = ""; output = ""; status = ""
                        } label: { Text("清空") }
                    }
                } header: {
                    Text("买家机器码")
                } footer: {
                    Text("APP 里显示成 XXXX-XXXX-XXXX-XXXX。只去掉空格并转大写，连字符必须保留，否则签出来的码验不过。")
                }

                Section("授权码") {
                    Button {
                        generate()
                    } label: {
                        Label("生成并复制授权码", systemImage: "signature")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(signer == nil)

                    if !output.isEmpty {
                        Text(output)
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                        Button {
                            UIPasteboard.general.string = output
                            status = "已复制到剪贴板"
                            isError = false
                        } label: { Label("再复制一次", systemImage: "doc.on.doc") }
                    }

                    if !status.isEmpty {
                        Text(status)
                            .font(.footnote)
                            .foregroundStyle(isError ? Color.red : Color.green)
                    }
                    if !keyProblem.isEmpty {
                        Text(keyProblem).font(.footnote).foregroundStyle(Color.red)
                    }
                }

                if !store.records.isEmpty {
                    Section("最近生成（点按复制）") {
                        ForEach(store.records) { record in
                            Button {
                                UIPasteboard.general.string = record.token
                                status = "已复制 \(record.code)"
                                isError = false
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(record.code)
                                        .font(.system(.subheadline, design: .monospaced))
                                    Text(record.token)
                                        .font(.system(.caption2, design: .monospaced))
                                        .lineLimit(2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        Button(role: .destructive) {
                            store.removeAll()
                        } label: { Text("清空记录") }
                    }
                }

                Section {
                    if publicKeyHex.isEmpty {
                        Text("未内置私钥").font(.system(.caption, design: .monospaced))
                    } else {
                        Text(publicKeyHex)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                        Text("应与外壳内 k1^k2 异或还原出的公钥一致：E4B7B1F5…6BD4E")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("私钥公钥指纹（自检用）")
                } footer: {
                    Text("本机安装包内含签发私钥（已做字符级混淆）。请只装在自己的设备上，不要把这个 IPA 发给买家。")
                }
            }
            .navigationTitle("BotW 授权码")
            .onAppear(perform: bootstrap)
        }
    }

    private func bootstrap() {
        guard signer == nil, keyProblem.isEmpty else { return }
        do {
            signer = try KeygenSigner()
        } catch {
            keyProblem = error.localizedDescription
        }
    }

    private func generate() {
        guard let signer else {
            status = "私钥未就绪"
            isError = true
            return
        }
        let code = KeygenSigner.normalize(input)
        guard !code.isEmpty else {
            status = "请先输入机器码"
            isError = true
            return
        }
        do {
            let token = try signer.sign(code)
            guard signer.verify(deviceCode: code, token: token) else {
                status = "自校验失败，请检查私钥"
                isError = true
                return
            }
            input = code
            output = token
            UIPasteboard.general.string = token
            status = "✅ 自校验通过，已复制到剪贴板"
            isError = false
            inputFocused = false
            store.add(code: code, token: token)
        } catch {
            status = error.localizedDescription
            isError = true
        }
    }
}
