import SwiftUI

/// Pairing with the six digits: which PC, then its code. With only one PC in the network the first question is left out.
struct CodeView: View {
    @EnvironmentObject private var model: Model
    @Environment(\.dismiss) private var dismiss
    @StateObject private var finder = Finder()
    @State private var target: CodeAttempt.Target? = Model.firstTarget
    @State private var byHand = false               // chosen by the user, so Back leads to the list again
    @State private var slow = false                 // nothing found for a while
    @State private var digits = Model.firstDigits
    @State private var asking = false
    @State private var address = ""
    @State private var badAddress = false
    @FocusState private var typing: Bool

    var body: some View {
        Group {
            if let target { code(target) } else { list }
        }
        .background(.black)
        .navigationBarBackButtonHidden()
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { back() } label: { Label("Back", systemImage: "chevron.backward") }
            }
        }
        .onAppear { finder.start() }
        .onDisappear { finder.stop(); model.cancelCode() }
        .task(id: finder.names) {
            guard Model.demo == nil, target == nil, !byHand, finder.names.count == 1 else { return }
            try? await Task.sleep(for: .seconds(1))         // perhaps there is another one
            guard !Task.isCancelled, target == nil, !byHand, !asking, let only = finder.names.first else { return }
            target = .name(only)
        }
        .task {
            try? await Task.sleep(for: .seconds(6))
            slow = true
        }
    }

    private func back() {
        model.cancelCode()
        digits = ""
        if target != nil, byHand { target = nil } else { dismiss() }
    }

    private func heading(_ title: String, _ text: String, warning: Bool = false) -> some View {
        VStack(spacing: 8) {
            Text(title).font(.title.bold()).accessibilityAddTraits(.isHeader)
            Text(text).foregroundStyle(warning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    // MARK: Which PC

    private var list: some View {
        VStack(spacing: 0) {
            heading("Choose Your PC", !finder.names.isEmpty ? "Found on your Wi-Fi." : finder.notAllowed ? "Local network access is off." :
                        slow ? "Open “Connect your iPhone” in k-mic on your PC." : "Looking for your PC…")
            List {
                if !finder.names.isEmpty {
                    Section {
                        ForEach(finder.names, id: \.self) { name in
                            Button { choose(.name(name)) } label: {
                                HStack {
                                    Text(name).foregroundStyle(Color.primary)
                                    Spacer()
                                    Image(systemName: "chevron.forward").imageScale(.small).foregroundStyle(Color(uiColor: .tertiaryLabel)).accessibilityHidden(true)
                                }
                            }
                        }
                    }
                } else if finder.notAllowed {
                    Section { Button("Open iPhone Settings") { openSettings() } }
                }
                Section {
                    Button("Enter Address…") { asking = true }
                } footer: {
                    Text(badAddress ? "This is not an address in your network. It looks like 192.168.1.20." : "If your PC is not listed. The address is shown above the QR code.")
                        .foregroundStyle(badAddress ? Color.orange : Color(uiColor: .secondaryLabel))       // .secondary would be dimmed twice here
                }
            }
            .scrollContentBackground(.hidden)
        }
        .alert("PC Address", isPresented: $asking) {
            TextField("192.168.1.20", text: $address)
                .keyboardType(.numbersAndPunctuation)
                .autocorrectionDisabled()
            Button("Cancel", role: .cancel) {}
            Button("Continue") {
                let typed = address.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
                badAddress = !Wire.isPrivate(typed)
                if !badAddress { choose(.address(typed)) }
            }
        } message: {
            Text("Enter the address shown by k-mic on your PC.")
        }
    }

    private func choose(_ new: CodeAttempt.Target) {
        byHand = true
        model.cancelCode()
        digits = ""
        target = new
    }

    // MARK: Its code

    private func code(_ target: CodeAttempt.Target) -> some View {
        VStack(spacing: 32) {
            heading("Enter the Code", model.pairingNow ? "Connecting…" : model.codeNote ?? "Shown by k-mic on \(target.text).", warning: !model.pairingNow && model.codeNote != nil)
            ZStack {
                // Takes what is typed; the boxes show it.
                TextField("", text: $digits)
                    .keyboardType(.numberPad)
                    .autocorrectionDisabled()
                    .focused($typing)
                    .foregroundStyle(.clear)
                    .tint(.clear)
                    .accessibilityLabel("Code, six digits")
                HStack(spacing: 6) {
                    ForEach(0..<6, id: \.self) { place in
                        box(place)
                        if place == 2 { Color.clear.frame(width: 8, height: 1) }
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 24)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .onTapGesture { typing = true }
        .task { typing = true }
        .onChange(of: digits) {
            let clean = String(digits.compactMap(\.wholeNumberValue).map { String($0) }.joined().prefix(6))
            if clean != digits { digits = clean; return }
            guard clean.count == 6, !model.pairingNow else { return }
            model.entered(clean, for: target)
            if !model.pairingNow { digits = "" }
        }
        .onChange(of: model.pairingNow) { if !model.pairingNow { digits = "" } }
    }

    private func box(_ place: Int) -> some View {
        let all = Array(digits), next = place == all.count && !model.pairingNow
        return Text(place < all.count ? String(all[place]) : " ")
            .font(.title.weight(.semibold).monospacedDigit())
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .frame(maxWidth: 48)
            .frame(height: 58)
            .background(Color.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay { if next { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.accentColor, lineWidth: 2) } }
    }
}
