import SwiftUI

struct LoginView: View {
    @EnvironmentObject private var model: AppModel
    @State private var email = ""
    @State private var password = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Email", text: $email)
                        .textContentType(.username)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                } header: {
                    Text("AIWIT / EKEN account")
                } footer: {
                    Text("Your login is stored only in this device's Keychain.")
                }

                Section {
                    Button {
                        Task { await model.signIn(email: email.trimmingCharacters(in: .whitespaces),
                                                  password: password) }
                    } label: {
                        HStack {
                            Text("Sign In")
                            if model.isBusy { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(model.isBusy || email.isEmpty || password.isEmpty)
                }

                if let err = model.errorMessage {
                    Section {
                        Text(err).foregroundStyle(.red).font(.footnote)
                    }
                }
            }
            .navigationTitle("SnoopBell")
            .onAppear { if email.isEmpty { email = model.email } }
        }
    }
}
