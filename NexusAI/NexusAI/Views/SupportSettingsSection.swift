import SwiftUI
import SwiftData

struct SupportSettingsSection: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.palette) private var palette
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        @Bindable var settings = settings

        Section {
            Toggle("Care reminders", isOn: $settings.careRemindersEnabled)
                .onChange(of: settings.careRemindersEnabled) { _, _ in
                    Task { await CareService.rescheduleAllReminders(context: modelContext) }
                }
            Stepper(value: $settings.waterIntervalMin, in: 15...240, step: 5) {
                intervalRow("Water", minutes: settings.waterIntervalMin)
            }
            Stepper(value: $settings.foodIntervalMin, in: 60...480, step: 15) {
                intervalRow("Food", minutes: settings.foodIntervalMin)
            }
            Stepper(value: $settings.bathroomIntervalMin, in: 30...300, step: 15) {
                intervalRow("Bathroom", minutes: settings.bathroomIntervalMin)
            }
            Stepper(value: $settings.breakIntervalMin, in: 15...180, step: 5) {
                intervalRow("Break", minutes: settings.breakIntervalMin)
            }
            HStack {
                Text("Quiet hours start")
                Spacer()
                TextField("22:30", text: $settings.quietStart)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.numbersAndPunctuation)
                    .frame(maxWidth: 80)
            }
            HStack {
                Text("Quiet hours end")
                Spacer()
                TextField("07:30", text: $settings.quietEnd)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.numbersAndPunctuation)
                    .frame(maxWidth: 80)
            }
            Toggle("Sync care to dashboard", isOn: $settings.syncCareToDashboard)
        } header: {
            Text("Care").foregroundStyle(palette.overlay2)
        } footer: {
            Text("Gentle nudges for water, food, breaks, and bathroom. Quiet hours pause reminders.")
                .foregroundStyle(palette.overlay1)
        }

        Section {
            Toggle("Time chimes", isOn: $settings.timeChimesEnabled)
                .onChange(of: settings.timeChimesEnabled) { _, _ in
                    Task { await TimeChimeService.refreshIfEnabled() }
                }
            Stepper(value: $settings.timeChimeIntervalMin, in: 10...120, step: 5) {
                intervalRow("Chime every", minutes: settings.timeChimeIntervalMin)
            }
        } header: {
            Text("Time awareness").foregroundStyle(palette.overlay2)
        } footer: {
            Text("Optional repeating notifications so time does not slip away unnoticed.")
                .foregroundStyle(palette.overlay1)
        }

        Section {
            TextField("https://netcup-gateway.taild5c0d3.ts.net", text: $settings.dashboardURL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } header: {
            Text("Command center").foregroundStyle(palette.overlay2)
        } footer: {
            Text("Tailscale URL for your home dashboard summary and brief.")
                .foregroundStyle(palette.overlay1)
        }
    }

    private func intervalRow(_ label: String, minutes: Int) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text("\(minutes) min")
                .foregroundStyle(palette.subtext0)
                .monospacedDigit()
        }
    }
}