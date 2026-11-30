import AppKit
import BurrowCore
import SwiftUI

/// First-run guide: import machines from ~/.ssh/config, create a first
/// project, and point at the menu bar. Shown once, when the config is empty.
struct OnboardingView: View {
    @Bindable var model: MainViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch model.onboarding {
            case .welcome?: welcome
            case .machines?: machines
            case .project?: project
            case .done?: done
            case nil: EmptyView()
            }
        }
        // Sheets don't wrap text unless told to.
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
        .frame(width: 500)
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56)
                Text("Welcome to Burrow").font(.title2.bold())
            }
            Text("Burrow keeps your SSH tunnels one click away. You set up **machines** (the SSH hosts to go through) and **projects** (sets of ports to forward), then turn projects on and off from the menu bar.")
            Text("Burrow uses your Mac's own ssh, so your keys, ssh-agent and ~/.ssh/config work as they do in Terminal.")
                .foregroundStyle(.secondary)
            HStack {
                Button("Skip") { model.finishOnboarding() }
                Spacer()
                Button("Get Started") { model.onboarding = .machines }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
    }

    private var machines: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Which machines do you connect through?").font(.title3.bold())
            if model.sshAliases.isEmpty {
                Text("No hosts found in ~/.ssh/config. You can add machines by hand afterwards with File → New Machine.")
                    .foregroundStyle(.secondary)
            } else {
                Text("These hosts are in your ~/.ssh/config. Pick the ones to use with Burrow; you can add more later.")
                    .foregroundStyle(.secondary)
                List(model.sshAliases, id: \.self) { alias in
                    Toggle(alias, isOn: Binding(
                        get: { model.importChoices.contains(alias) },
                        set: { on in
                            if on { model.importChoices.insert(alias) } else { model.importChoices.remove(alias) }
                        }
                    ))
                }
                .frame(height: 180)
            }
            HStack {
                Button("Back") { model.onboarding = .welcome }
                Spacer()
                Button(model.importChoices.isEmpty ? "Next" : "Add \(model.importChoices.count) and Continue") {
                    model.onboardingImport()
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
    }

    private var project: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Your first project").font(.title3.bold())
            if model.config.machines.isEmpty {
                Text("Projects need a machine to tunnel through. Add one with File → New Machine, then create a project with File → New Project.")
                    .foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Finish") { model.finishOnboarding() }.buttonStyle(.borderedProminent)
                }
            } else {
                Text("A project is a set of ports you use together, like the database and cache of one app.")
                    .foregroundStyle(.secondary)
                Form {
                    TextField("Name", text: $model.onboardingProjectName, prompt: Text("e.g. Shop backend"))
                    Picker("Through", selection: $model.onboardingMachine) {
                        ForEach(model.config.machines) { Text($0.name).tag(Optional($0.id)) }
                    }
                    TextField("Port on this Mac", value: $model.onboardingPort, format: .number.grouping(.never))
                    TextField("Reaches", text: $model.onboardingTarget, prompt: Text("db.internal:5432"))
                    Text("Connecting to 127.0.0.1:\(String(model.onboardingPort)) on this Mac will reach \(model.onboardingTarget.isEmpty ? "the target" : model.onboardingTarget) as seen from the machine.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .formStyle(.grouped)
                .frame(height: 250)
                if let problem = model.onboardingProblem {
                    Label(problem, systemImage: "xmark.octagon.fill").foregroundStyle(.red).font(.callout)
                }
                HStack {
                    Button("Skip") { model.onboarding = .done }
                    Spacer()
                    Button("Create Project") { model.onboardingCreateProject() }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                }
            }
        }
    }

    private var done: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("You're set", systemImage: "checkmark.circle.fill").font(.title2.bold()).foregroundStyle(.green)
            Text("Turn projects on and off from the hare in the menu bar, or with the **Active** switch here. A dot on the hare means something needs a look: orange for skipped ports or reconnecting, red for errors.")
            Text("Burrow reconnects after sleep and network changes, and brings your projects back when it starts.")
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Done") { model.finishOnboarding() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
    }
}
