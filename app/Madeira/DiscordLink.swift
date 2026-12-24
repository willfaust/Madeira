import AuthenticationServices
import SwiftUI

// (discord-link) "Link Discord" in Settings, under the Player ID. Optional. The player signs in on Discord's own page
// and Madeira's server ties their Discord username to their Player ID, so the team knows whose logs it is reading.
// Discord is asked for the username only (scope `identify`); this app never sees a password, a token or a secret.
// The server side is worker/src/discordlink.ts.
//
// The way back is madeira://discord-link?ticket=... The system sign-in sheet hands it to the app that opened the sheet,
// so a copy of Madeira signed under another app ID gets it too. If the player finishes in the Discord app instead, iOS
// opens the same address and MadeiraApp's onOpenURL passes it on. The ticket only works with the install id that
// started the sign-in, so an address somebody else sends does nothing.
//
// Off switch: env.MADEIRA_DISCORD_LINK = 0 in madeira.cfg: no row in Settings and nothing is asked of the server.

@MainActor
final class DiscordLink: ObservableObject {
    static let shared = DiscordLink()
    nonisolated static let scheme = "madeira"
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_DISCORD_LINK") && GetHelp.key != nil && GetHelp.playerID != nil }

    /// The linked Discord username, as the server last said; nil when not linked.
    @Published private(set) var username: String? = UserDefaults.standard.string(forKey: nameKey) {
        didSet { UserDefaults.standard.set(username, forKey: Self.nameKey) }
    }
    @Published private(set) var busy = false
    /// false once the server says linking is off: the row goes, unless this copy is linked (so it can still unlink).
    @Published private(set) var available = true
    /// What went wrong, in words for the player.
    @Published var problem: String?

    private static let nameKey = "discord-link-name"
    private static let checkedKey = "discord-link-checked"

    struct Reply: Decodable {
        var ok: Bool
        var message: String?
        var url: String?
        var username: String?
        var enabled: Bool?
    }

    enum Back: Equatable { case ticket(String), cancelled, failed(String) }

    /// Reads madeira://discord-link?...; nil when the address is for something else.
    nonisolated static func back(_ url: URL) -> Back? {
        guard url.scheme?.lowercased() == scheme, url.host?.lowercased() == "discord-link" else { return nil }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let ticket = items.first(where: { $0.name == "ticket" })?.value, !ticket.isEmpty { return .ticket(ticket) }
        switch items.first(where: { $0.name == "error" })?.value {
        case "cancelled": return .cancelled
        case "expired": return .failed("That sign-in ran out. Try again.")
        case "off": return .failed("Linking Discord isn't available right now. Try again later.")
        default: return .failed("Discord didn't confirm the sign-in. Try again.")
        }
    }

    /// `signIn` shows Discord's page and returns the address it came back with.
    func link(signIn: (URL) async throws -> URL) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        guard let start = await ask("start") else { return }
        guard start.ok, let url = start.url.flatMap(URL.init(string:)), url.scheme == "https", url.host == "discord.com" else {
            return fail(start.message)
        }
        do {
            await finish(try await signIn(url))
        } catch {
            // Closed by the player, also after finishing in the Discord app (onOpenURL has the answer then).
            if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin { return }
            LogStore.shared.log("[discord-link] sign-in sheet failed: \((error as NSError).domain) \((error as NSError).code)", level: .error)
            fail("The Discord sign-in page couldn't open. Try again.")
        }
    }

    /// onOpenURL: true when the address was ours.
    func handle(_ url: URL) -> Bool {
        guard Self.back(url) != nil else { return false }
        if Self.enabled { Task { await finish(url) } }
        return true
    }

    private func finish(_ url: URL) async {
        switch Self.back(url) {
        case .ticket(let ticket):
            guard let reply = await ask("finish", ticket: ticket) else { return }
            guard reply.ok, let name = reply.username else { return fail(reply.message) }
            username = name
            problem = nil
            LogStore.shared.log("[discord-link] linked")   // never the name: logs get posted in public
        case .cancelled: break
        case .failed(let why): fail(why)
        case nil: fail(nil)
        }
    }

    func unlink() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        guard let reply = await ask("unlink") else { return }
        guard reply.ok else { return fail(reply.message) }
        username = nil
        LogStore.shared.log("[discord-link] unlinked")
    }

    /// Asks the server whether this copy is linked. Quiet: a failure keeps what was shown.
    func refresh() async {
        guard Self.enabled, !busy, let reply = await ask("status", quiet: true), !busy else { return }
        available = reply.enabled ?? available
        guard reply.ok else { return }
        username = reply.username
        UserDefaults.standard.set(Date(), forKey: Self.checkedKey)
    }

    /// At app start, for a linked player, at most once a week: the server drops a match nobody has used for 180 days.
    /// Also after the clock was ahead and is right again (hunt2-clock). Off: env.MADEIRA_HUNT2_CLOCK = 0.
    func renewIfDue() {
        guard username != nil else { return }
        let last = UserDefaults.standard.object(forKey: Self.checkedKey) as? Date ?? .distantPast
        let since = Date().timeIntervalSince(last)
        if since > 7 * 86_400 || (-since > 7 * 86_400 && MadeiraConfig.flag("MADEIRA_HUNT2_CLOCK")) { Task { await refresh() } }
    }

    private func fail(_ message: String?) { problem = L(message ?? "Something went wrong. Try again in a few minutes.") }

    private func ask(_ step: String, ticket: String? = nil, quiet: Bool = false) async -> Reply? {
        guard let key = GetHelp.key else { return nil }
        var body = ["install_id": GetHelp.installID]
        body["ticket"] = ticket
        let data = (try? JSONEncoder().encode(body)) ?? Data()
        var request = GetHelpCore.urlRequest("discord-link/" + step, key: key, body: data)
        request.timeoutInterval = 30
        do {
            let (answer, response) = try await URLSession.shared.data(for: request)
            if let reply = try? JSONDecoder().decode(Reply.self, from: answer) { return reply }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            LogStore.shared.log("[discord-link] \(step): HTTP \(status)", level: quiet ? .info : .error)
            if status == 404 { return Reply(ok: false, message: "Linking Discord isn't available right now. Try again later.", enabled: false) }
            if !quiet { fail(nil) }
        } catch {
            LogStore.shared.log("[discord-link] \(step): \((error as NSError).domain) \((error as NSError).code)", level: quiet ? .info : .error)
            if !quiet { fail("Madeira's server couldn't be reached. Check your connection and try again.") }
        }
        return nil
    }
}

/// The Discord rows in Settings, under Version and Player ID.
struct DiscordLinkSection: View {
    @ObservedObject private var discord = DiscordLink.shared
    @Environment(\.webAuthenticationSession) private var web
    @State private var asking = false
    @State private var unlinking = false

    var body: some View {
        if discord.available || discord.username != nil { section }
    }

    private var section: some View {
        Section {
            if let name = discord.username {
                LabeledContent(L("Discord"), value: "@" + name)
                row(L("Unlink Discord"), role: .destructive) { unlinking = true }
                    .confirmationDialog(L("Unlink Discord?"), isPresented: $unlinking, titleVisibility: .visible) {
                        Button(L("Unlink"), role: .destructive) { Task { await discord.unlink() } }
                        Button(L("Cancel"), role: .cancel) {}
                    } message: {
                        Text(L("Your Discord username and ID are deleted from Madeira's server, for every copy of Madeira you linked. Your logs stay, under your Player ID only."))
                    }
            } else {
                row(discord.busy ? L("Linking…") : L("Link Discord"), role: nil) { asking = true }
                    .alert(L("Link Discord?"), isPresented: $asking) {
                        Button(L("Continue")) { Task { await signIn() } }
                        Button(L("Cancel"), role: .cancel) {}
                    } message: {
                        Text(L("The Madeira team will see your Discord username next to your Player ID, so your logs will show them who you are. This includes logs you already sent.\n\nMadeira's server keeps your Player ID, Discord username and Discord ID. It can't see your password, email, messages or servers. You can unlink at any time."))
                    }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("Optional. Lets the Madeira team know which logs are yours."))
                Link(L("What is stored"), destination: GetHelpCore.server.appendingPathComponent("discord-link/privacy")).font(.footnote)
            }
        }
        .task { await discord.refresh() }
    }

    private func signIn() async {
        await discord.link { url in
            try await web.authenticate(using: url, callbackURLScheme: DiscordLink.scheme, preferredBrowserSession: .shared)
        }
    }

    private func row(_ title: String, role: ButtonRole?, action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            HStack {
                Text(title)
                Spacer()
                if discord.busy { ProgressView() }
            }
            .padRowFill()
        }
        .disabled(discord.busy)
        .padItem("discord-link", cornerRadius: 12, inset: -6, press: action)
        .alert(L("Discord"), isPresented: Binding(get: { discord.problem != nil }, set: { if !$0 { discord.problem = nil } })) {
            Button(L("OK"), role: .cancel) {}
        } message: { Text(discord.problem ?? "") }
    }
}
