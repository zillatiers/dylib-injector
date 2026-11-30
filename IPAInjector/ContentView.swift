import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var dylibURL: URL?
    @State private var ipaURL: URL?
    @State private var outputURL: URL?
    @State private var status: String = "choose a .dylib, then choose a game .ipa"
    @State private var errorMessage: String?
    @State private var isPickingDylib = false
    @State private var isPickingIPA = false
    @State private var isWorking = false
    @State private var weakLink = false

    var body: some View {
        NavigationView {
            VStack(spacing: 16) {
                header

                fileRow(
                    title: ".dylib",
                    value: dylibURL?.lastPathComponent ?? "none",
                    action: { isPickingDylib = true }
                )

                fileRow(
                    title: "game .ipa",
                    value: ipaURL?.lastPathComponent ?? "none",
                    action: { isPickingIPA = true }
                )

                Toggle("weak link (LC_LOAD_WEAK_DYLIB)", isOn: $weakLink)
                    .toggleStyle(.switch)

                Button(action: inject) {
                    Label("Inject + make .ipa", systemImage: "plus.app")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(dylibURL == nil || ipaURL == nil || isWorking)

                if isWorking {
                    ProgressView()
                }

                Text(status)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if let errorMessage = errorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundColor(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if let outputURL = outputURL {
                    ShareLink(item: outputURL) {
                        Label("share injected .ipa", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Text(outputURL.path)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Spacer()
            }
            .padding()
            .navigationTitle("IPA Injector")
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(.stack)
        .fileImporter(isPresented: $isPickingDylib, allowedContentTypes: [dylibType, .data]) { result in
            handlePick(result, target: .dylib)
        }
        .fileImporter(isPresented: $isPickingIPA, allowedContentTypes: [ipaType, .zip, .data]) { result in
            handlePick(result, target: .ipa)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("no jailbreak .ipa injector")
                .font(.title2.bold())
            Text("select dylib → select game .ipa → inject → share. output is unsigned; sign + sideload it.")
                .font(.footnote)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func fileRow(title: String, value: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(value)
                        .font(.body)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Image(systemName: "folder")
            }
            .padding()
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(UIColor.secondarySystemBackground)))
        }
        .buttonStyle(.plain)
    }

    private var dylibType: UTType {
        UTType(filenameExtension: "dylib") ?? .data
    }

    private var ipaType: UTType {
        UTType(filenameExtension: "ipa") ?? .zip
    }

    private enum PickTarget {
        case dylib
        case ipa
    }

    private func handlePick(_ result: Result<URL, Error>, target: PickTarget) {
        errorMessage = nil
        do {
            let url = try result.get()
            switch target {
            case .dylib:
                dylibURL = url
                status = "selected dylib: \(url.lastPathComponent)"
            case .ipa:
                ipaURL = url
                status = "selected game .ipa: \(url.lastPathComponent)"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func inject() {
        guard let dylibURL = dylibURL, let ipaURL = ipaURL else { return }
        isWorking = true
        errorMessage = nil
        outputURL = nil
        status = "injecting…"

        let weakLinkValue = weakLink
        Task {
            do {
                let output = try await Task.detached(priority: .userInitiated) {
                    try IPAInjector.inject(
                        ipaURL: ipaURL,
                        dylibURL: dylibURL,
                        weak: weakLinkValue
                    )
                }.value

                await MainActor.run {
                    self.outputURL = output
                    self.status = "done: \(output.lastPathComponent). share/save, then sign + sideload."
                    self.isWorking = false
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.status = "injection failed"
                    self.isWorking = false
                }
            }
        }
    }
}
