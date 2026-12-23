// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Copyright (C) 2025-2026 Bain Gurley

//
//  TvheadendService.swift
//  Rivulet
//
//  Tvheadend client: server check, channels, guide and stream URLs over its JSON
//  API. The login answers Tvheadend's Digest challenge and never goes in a URL;
//  signed-in streams use a ticketed URL fetched just before each play.
//

import Foundation

/// A Tvheadend server and, unless it allows anonymous streaming, a login on it.
nonisolated struct TvheadendAccount: Sendable, Equatable {
    let server: URL
    let username: String?
    let password: String?

    var isSignedIn: Bool { username != nil }

    var credential: BoundedDownload.ServerCredential? {
        username.map {
            .init(origin: server, value: URLCredential(user: $0, password: password ?? "", persistence: .none))
        }
    }
}

enum TvheadendError: LocalizedError, Equatable {
    /// The server needs a login and none was given.
    case loginRequired
    case invalidLogin
    /// Signed in, but the user lacks the right this call needs.
    case forbidden
    case notTvheadend
    /// The ticket playlist held no stream.
    case noTicket
    case httpError(Int)

    /// nil for an HTTP error, which callers describe as unreachable.
    var errorDescription: String? {
        switch self {
        case .loginRequired: String(localized: "This Tvheadend server needs a username and password.")
        case .invalidLogin: String(localized: "Tvheadend didn't accept that username and password.")
        // Tvheadend also answers a changed password with 403 once signed in.
        case .forbidden: String(localized: "Tvheadend refused this user. Check its password and rights in Tvheadend.")
        case .notTvheadend: String(localized: "That address isn't a Tvheadend server. Check the address and port.")
        case .noTicket: String(localized: "Tvheadend didn't give Rivulet a stream for this user. Check its streaming rights, or update Tvheadend.")
        case .httpError: nil
        }
    }
}

struct TvheadendChannel: Sendable, Equatable {
    let uuid: String
    let name: String
    let number: ChannelNumber?
    let iconURL: URL?
    let group: String?
}

struct TvheadendEvent: Sendable, Equatable {
    let eventId: Int
    let channelUUID: String
    let start: Date
    let stop: Date
    let title: String
    let subtitle: String?
    let description: String?
    /// Tvheadend's on-screen episode text ("S14 E18").
    let episode: String?
    let seriesLink: String?
    let isNew: Bool
    let imageURL: URL?
    /// Tvheadend's `copyright_year`; read only when there is no episode text.
    var year: Int? = nil
}

actor TvheadendService {
    let account: TvheadendAccount
    let session: URLSession

    init(account: TvheadendAccount, session: URLSession? = nil) {
        self.account = account
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        config.httpAdditionalHeaders = LiveTVClientIdentity.streamHeaders
        self.session = session ?? URLSession(configuration: config)
    }

    // MARK: URLs

    nonisolated func streamURL(channelUUID: String) -> URL {
        url("stream/channel/\(channelUUID)", ["profile": "pass"])
    }

    nonisolated func url(_ path: String, _ query: KeyValuePairs<String, String> = [:]) -> URL {
        var components = URLComponents(url: account.server.appending(path: path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        return components.url!
    }

    // MARK: Requests

    /// Passes when the address answers as Tvheadend. Every valid user may read
    /// serverinfo, so a 403 here means the login itself was refused.
    func verify() async throws {
        let info = try await json(url("api/serverinfo"), loginCheck: true)
        guard (info as? [String: Any])?["sw_version"] != nil else { throw TvheadendError.notTvheadend }
    }

    /// Enabled channels. A tag list that fails only costs the groups.
    func fetchChannels() async throws -> [TvheadendChannel] {
        async let grid = json(url("api/channel/grid", ["limit": "10000"]))
        let tags = try? await json(url("api/channeltag/grid", ["limit": "1000"]))
        return Self.channels(from: try await grid, tags: tags, server: account.server, signedIn: account.isSignedIn)
    }

    /// The guide airing between `from` and `to`, earliest first. A DVB guide runs
    /// to two weeks, so asking for all of it would hold tens of megabytes of JSON.
    func fetchEvents(from: Date, to: Date) async throws -> [TvheadendEvent] {
        Self.events(from: try await json(eventsURL(from: from, to: to), limit: BoundedDownload.guideLimit), server: account.server)
    }

    nonisolated func eventsURL(from: Date, to: Date) -> URL {
        let clauses: [[String: Any]] = [
            ["field": "stop", "type": "numeric", "comparison": "gt", "value": Int(from.timeIntervalSince1970)],
            ["field": "start", "type": "numeric", "comparison": "lt", "value": Int(to.timeIntervalSince1970)]
        ]
        let filter = String(decoding: (try? JSONSerialization.data(withJSONObject: clauses, options: [.sortedKeys])) ?? Data(),
                            as: UTF8.self)
        return url("api/epg/events/grid", ["limit": "50000", "sort": "start", "dir": "ASC", "filter": filter])
    }

    /// A stream URL carrying a fresh ticket. Tickets expire after five minutes,
    /// so this is fetched for every play and never cached.
    func ticketedStreamURL(channelUUID: String) async throws -> URL {
        let data = try await fetch(url("playlist/ticket/channel/\(channelUUID)"), limit: BoundedDownload.playlistLimit)
        guard let url = Self.ticketURL(fromPlaylist: data, server: account.server) else {
            throw TvheadendError.noTicket
        }
        return url
    }

    /// A signed-in server may answer the all-recordings playlist as an anonymous
    /// request with an empty 200 response. The individual DVR playlist checks
    /// recording access, so it challenges for the configured login instead.
    func ticketedRecordingURL(recordingUUID: String) async throws -> URL {
        if let shortID = Self.recordingShortID(recordingUUID) {
            do {
                let data = try await fetch(url("playlist/ticket/dvrid/\(shortID)"), limit: BoundedDownload.playlistLimit)
                if let result = Self.recordingTicketURL(fromPlaylist: data, server: account.server, recordingUUID: recordingUUID) {
                    return result
                }
            } catch TvheadendError.httpError(let status) where status == 400 || status == 404 {
                // Older servers may not implement the per-recording endpoint.
            }
        }
        let data = try await fetch(url("playlist/ticket/recordings"), limit: BoundedDownload.playlistLimit)
        guard let url = Self.recordingTicketURL(fromPlaylist: data, server: account.server, recordingUUID: recordingUUID) else {
            throw TvheadendError.noTicket
        }
        return url
    }

    /// Tvheadend's idnode short UUID on little-endian servers (x86/ARM):
    /// first four UUID bytes in native order, masked to a positive signed int.
    /// Always verify the returned full UUID before passing a ticket to the player.
    nonisolated static func recordingShortID(_ uuid: String) -> UInt32? {
        guard uuid.count == 32, uuid.utf8.count == 32,
              uuid.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
              let prefix = UInt32(uuid.prefix(8), radix: 16) else { return nil }
        return prefix.byteSwapped & 0x7fff_ffff
    }

    nonisolated static func recordingTicketURL(fromPlaylist data: Data, server: URL, recordingUUID: String) -> URL? {
        String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
            .compactMap { URL(string: $0, relativeTo: server)?.absoluteURL }
            .first { candidate in
                candidate.path.hasSuffix("/dvrfile/\(recordingUUID)") &&
                candidate.host == server.host && candidate.scheme == server.scheme &&
                candidate.port == server.port
            }
    }

    func json(_ url: URL, loginCheck: Bool = false, limit: Int = BoundedDownload.playlistLimit) async throws -> Any {
        let (data, response) = try await BoundedDownload.data(for: URLRequest(url: url), limit: limit,
                                                              configuration: session.configuration,
                                                              credential: account.credential)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        return try Self.parse(data, status: status, signedIn: account.isSignedIn, loginCheck: loginCheck)
    }

    /// A form POST to the API. Tvheadend answers some writes with an empty body.
    func post(_ path: String, _ form: [String: String]) async throws -> Any? {
        var request = URLRequest(url: url(path))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formBody(form)
        let (data, response) = try await BoundedDownload.data(for: request, limit: BoundedDownload.playlistLimit,
                                                              configuration: session.configuration,
                                                              credential: account.credential)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        if (200...299).contains(status), data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D }) { return nil }
        return try Self.parse(data, status: status, signedIn: account.isSignedIn)
    }

    private func fetch(_ url: URL, limit: Int) async throws -> Data {
        let (data, response) = try await BoundedDownload.data(for: URLRequest(url: url), limit: limit,
                                                              configuration: session.configuration,
                                                              credential: account.credential)
        try Self.check((response as? HTTPURLResponse)?.statusCode ?? 200, signedIn: account.isSignedIn)
        return data
    }

    /// `application/x-www-form-urlencoded`, escaping everything but unreserved
    /// characters: a title's `&`, `=` or `+` must not split the form.
    nonisolated static func formBody(_ form: [String: String]) -> Data {
        var unreserved = CharacterSet.alphanumerics
        unreserved.insert(charactersIn: "-._~")
        func escape(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "" }
        return Data(form.sorted { $0.key < $1.key }.map { "\(escape($0.key))=\(escape($0.value))" }
            .joined(separator: "&").utf8)
    }

    // MARK: Decoding

    /// The reply as JSON, or the error its status describes. Never puts the body
    /// in an error.
    nonisolated static func parse(_ data: Data, status: Int, signedIn: Bool, loginCheck: Bool = false) throws -> Any {
        try check(status, signedIn: signedIn, loginCheck: loginCheck)
        guard let value = try? JSONSerialization.jsonObject(with: data), value is [String: Any] else {
            throw TvheadendError.notTvheadend
        }
        return value
    }

    /// Tvheadend answers a missing login with 401 and a refused one with 403.
    nonisolated static func check(_ status: Int, signedIn: Bool, loginCheck: Bool = false) throws {
        switch status {
        case 200...299: return
        case 401: throw signedIn ? TvheadendError.invalidLogin : TvheadendError.loginRequired
        case 403: throw signedIn && loginCheck ? TvheadendError.invalidLogin : TvheadendError.forbidden
        default: throw TvheadendError.httpError(status)
        }
    }

    /// Enabled channels in grid order. The group is the first tag that is not on
    /// every channel: Tvheadend's type and provider tags are, so they say nothing.
    nonisolated static func channels(from grid: Any, tags: Any?, server: URL, signedIn: Bool) -> [TvheadendChannel] {
        let entries = ((grid as? [String: Any])?["entries"] as? [[String: Any]] ?? [])
            .filter { $0["enabled"] as? Bool != false }
        let tagLists = entries.map { Set($0["tags"] as? [String] ?? []) }
        let everywhere = tagLists.dropFirst().reduce(tagLists.first ?? []) { $0.intersection($1) }
        let tagNames: [(uuid: String, name: String)] = ((tags as? [String: Any])?["entries"] as? [[String: Any]] ?? [])
            .compactMap { tag in
                guard tag["enabled"] as? Bool != false, tag["internal"] as? Bool != true,
                      let uuid = string(tag["uuid"]), let name = string(tag["name"]),
                      !everywhere.contains(uuid) else { return nil }
                return (uuid, name)
            }

        return zip(entries, tagLists).compactMap { entry, channelTags in
            guard let uuid = string(entry["uuid"]), let name = string(entry["name"]) else { return nil }
            let number = (entry["number"] as? NSNumber).flatMap { ChannelNumber($0.stringValue) }.flatMap { $0.major > 0 ? $0 : nil }
            return TvheadendChannel(uuid: uuid, name: name, number: number,
                                    iconURL: icon(entry, server: server, signedIn: signedIn),
                                    group: tagNames.first { channelTags.contains($0.uuid) }?.name)
        }
    }

    /// Tvheadend may return an external URL or a relative imagecache path.
    /// The tvOS image loader authenticates only to the configured server.
    private nonisolated static func icon(_ entry: [String: Any], server: URL, signedIn: Bool) -> URL? {
        for candidate in [string(entry["icon_public_url"]), string(entry["icon"])].compactMap({ $0 }) {
            if let url = artworkURL(candidate, server: server) { return url }
        }
        return nil
    }

    /// Local configured artwork always takes priority. A small name-based
    /// fallback covers common German channels when Picons are missing or broken.
    /// Source: iptv-org/database data/logos.csv (active PNG entries, 2026-12-23).
    private nonisolated static let germanLogoURLs: [String: String] = [
        "DASERSTE": "https://upload.wikimedia.org/wikipedia/commons/thumb/d/d1/ARD_Dachmarke_2014.svg/960px-ARD_Dachmarke_2014.svg.png",
        "ARD": "https://upload.wikimedia.org/wikipedia/commons/thumb/d/d1/ARD_Dachmarke_2014.svg/960px-ARD_Dachmarke_2014.svg.png",
        "ZDF": "https://i.imgur.com/rtLb6m9.png",
        "RTL": "https://i.imgur.com/94K94k2.png",
        "RTLTELEVISION": "https://i.imgur.com/94K94k2.png",
        "RTL2": "https://upload.wikimedia.org/wikipedia/commons/thumb/f/f1/RTLZWEI_Logo_2019.svg/960px-RTLZWEI_Logo_2019.svg.png",
        "RTLII": "https://upload.wikimedia.org/wikipedia/commons/thumb/f/f1/RTLZWEI_Logo_2019.svg/960px-RTLZWEI_Logo_2019.svg.png",
        "RTLZWEI": "https://upload.wikimedia.org/wikipedia/commons/thumb/f/f1/RTLZWEI_Logo_2019.svg/960px-RTLZWEI_Logo_2019.svg.png",
        "VOX": "https://i.imgur.com/QPcmfZb.png",
        "VOXUP": "https://i.imgur.com/tUTspbW.png",
        "SAT1": "https://upload.wikimedia.org/wikipedia/commons/thumb/f/f8/Neues_Sat._1_Logo_transparent.png/960px-Neues_Sat._1_Logo_transparent.png",
        "SAT1GOLD": "https://upload.wikimedia.org/wikipedia/commons/thumb/6/6d/Sat.1_Gold_Logo_2019.svg/960px-Sat.1_Gold_Logo_2019.svg.png",
        "PRO7": "https://i.imgur.com/zZOk3nh.png",
        "PROSIEBEN": "https://i.imgur.com/zZOk3nh.png",
        "PROSIEBENMAXX": "https://upload.wikimedia.org/wikipedia/commons/thumb/e/e2/ProSieben_MAXX_Logo.svg/960px-ProSieben_MAXX_Logo.svg.png",
        "PRO7MAXX": "https://upload.wikimedia.org/wikipedia/commons/thumb/e/e2/ProSieben_MAXX_Logo.svg/960px-ProSieben_MAXX_Logo.svg.png",
        "KABEL1": "https://i.imgur.com/6pulSHZ.png",
        "KABELEINS": "https://i.imgur.com/6pulSHZ.png",
        "KABEL1DOKU": "https://upload.wikimedia.org/wikipedia/commons/thumb/0/07/Kabel_eins_Doku_Logo_2016.svg/960px-Kabel_eins_Doku_Logo_2016.svg.png",
        "KABELEINSDOKU": "https://upload.wikimedia.org/wikipedia/commons/thumb/0/07/Kabel_eins_Doku_Logo_2016.svg/960px-Kabel_eins_Doku_Logo_2016.svg.png",
        "SUPERRTL": "https://i.imgur.com/KbdK8t9.png",
        "RTLSUPER": "https://i.imgur.com/KbdK8t9.png",
        "RTLUP": "https://upload.wikimedia.org/wikipedia/commons/thumb/9/9a/RTLup_Logo_2021.svg/960px-RTLup_Logo_2021.svg.png",
        "NITRO": "https://upload.wikimedia.org/wikipedia/commons/thumb/8/87/Nitro_Logo.svg/960px-Nitro_Logo.svg.png",
        "RTLNITRO": "https://upload.wikimedia.org/wikipedia/commons/thumb/8/87/Nitro_Logo.svg/960px-Nitro_Logo.svg.png",
        "ZDFNEO": "https://i.imgur.com/1JIIGgL.png",
        "ZDFINFO": "https://i.imgur.com/vtq1IWp.png",
        "ARTE": "https://i.imgur.com/ecXMjNl.png",
        "3SAT": "https://upload.wikimedia.org/wikipedia/commons/thumb/8/81/3sat_2019.svg/960px-3sat_2019.svg.png",
        "DMAX": "https://upload.wikimedia.org/wikipedia/commons/thumb/9/98/DMAX_BLACK.svg/960px-DMAX_BLACK.svg.png",
        "TELE5": "https://upload.wikimedia.org/wikipedia/commons/thumb/5/5a/Tele_5_Logo_2021.svg/500px-Tele_5_Logo_2021.svg.png",
        "SIXX": "https://upload.wikimedia.org/wikipedia/commons/thumb/1/12/Sixx_Logo.svg/960px-Sixx_Logo.svg.png",
        "SPORT1": "https://i.imgur.com/Tsjt7v9.png",
        "KIKA": "https://i.imgur.com/vZdNp5S.png",
        "PHOENIX": "https://i.imgur.com/T1532t9.png",
        "NTV": "https://upload.wikimedia.org/wikipedia/commons/thumb/f/f6/N-tv_logo-september2017.svg/960px-N-tv_logo-september2017.svg.png",
        "WELT": "https://i.imgur.com/s4TZoxx.png",
        "N24DOKU": "https://upload.wikimedia.org/wikipedia/commons/thumb/3/3f/N24Doku.svg/960px-N24Doku.svg.png",
        "ONE": "https://upload.wikimedia.org/wikipedia/commons/thumb/3/3d/One_2022.svg/960px-One_2022.svg.png",
        "TAGESSCHAU24": "https://i.imgur.com/LH0Gctv.png",
        "BR": "https://upload.wikimedia.org/wikipedia/commons/thumb/5/51/Logo_Bayerischer_Rundfunk_2024.svg/960px-Logo_Bayerischer_Rundfunk_2024.svg.png",
        "BRFERNSEHEN": "https://upload.wikimedia.org/wikipedia/commons/thumb/5/51/Logo_Bayerischer_Rundfunk_2024.svg/960px-Logo_Bayerischer_Rundfunk_2024.svg.png",
        "BRSÜD": "https://upload.wikimedia.org/wikipedia/commons/thumb/5/51/Logo_Bayerischer_Rundfunk_2024.svg/960px-Logo_Bayerischer_Rundfunk_2024.svg.png",
        "BRNORD": "https://upload.wikimedia.org/wikipedia/commons/thumb/5/51/Logo_Bayerischer_Rundfunk_2024.svg/960px-Logo_Bayerischer_Rundfunk_2024.svg.png",
        "MDR": "https://upload.wikimedia.org/wikipedia/commons/thumb/6/61/MDR_Logo_2017.svg/960px-MDR_Logo_2017.svg.png",
        "MDRFERNSEHEN": "https://upload.wikimedia.org/wikipedia/commons/thumb/6/61/MDR_Logo_2017.svg/960px-MDR_Logo_2017.svg.png",
        "MDRSACHSEN": "https://upload.wikimedia.org/wikipedia/commons/thumb/6/61/MDR_Logo_2017.svg/960px-MDR_Logo_2017.svg.png",
        "MDRTHÜRINGEN": "https://upload.wikimedia.org/wikipedia/commons/thumb/6/61/MDR_Logo_2017.svg/960px-MDR_Logo_2017.svg.png",
        "MDRSANHALT": "https://upload.wikimedia.org/wikipedia/commons/thumb/6/61/MDR_Logo_2017.svg/960px-MDR_Logo_2017.svg.png",
        "NDR": "https://upload.wikimedia.org/wikipedia/commons/thumb/e/e9/Logo_NDR_Fernsehen_2017.svg/960px-Logo_NDR_Fernsehen_2017.svg.png",
        "NDRFERNSEHEN": "https://upload.wikimedia.org/wikipedia/commons/thumb/e/e9/Logo_NDR_Fernsehen_2017.svg/960px-Logo_NDR_Fernsehen_2017.svg.png",
        "NDRHAMBURG": "https://upload.wikimedia.org/wikipedia/commons/thumb/e/e9/Logo_NDR_Fernsehen_2017.svg/960px-Logo_NDR_Fernsehen_2017.svg.png",
        "NDRNIEDERSACHSEN": "https://upload.wikimedia.org/wikipedia/commons/thumb/e/e9/Logo_NDR_Fernsehen_2017.svg/960px-Logo_NDR_Fernsehen_2017.svg.png",
        "NDRSCHLESWIGHOLSTEIN": "https://upload.wikimedia.org/wikipedia/commons/thumb/e/e9/Logo_NDR_Fernsehen_2017.svg/960px-Logo_NDR_Fernsehen_2017.svg.png",
        "NDRMECKLENBURGVORPOMMERN": "https://upload.wikimedia.org/wikipedia/commons/thumb/e/e9/Logo_NDR_Fernsehen_2017.svg/960px-Logo_NDR_Fernsehen_2017.svg.png",
        "WDR": "https://upload.wikimedia.org/wikipedia/commons/thumb/2/22/WDR_Fernsehen_Logo_2018.svg/960px-WDR_Fernsehen_Logo_2018.svg.png",
        "WDRFERNSEHEN": "https://upload.wikimedia.org/wikipedia/commons/thumb/2/22/WDR_Fernsehen_Logo_2018.svg/960px-WDR_Fernsehen_Logo_2018.svg.png",
        "WDRKÖLN": "https://upload.wikimedia.org/wikipedia/commons/thumb/2/22/WDR_Fernsehen_Logo_2018.svg/960px-WDR_Fernsehen_Logo_2018.svg.png",
        "SWR": "https://upload.wikimedia.org/wikipedia/commons/thumb/2/26/SWR_Logo_2023.svg/960px-SWR_Logo_2023.svg.png",
        "SWRFERNSEHEN": "https://upload.wikimedia.org/wikipedia/commons/thumb/2/26/SWR_Logo_2023.svg/960px-SWR_Logo_2023.svg.png",
        "SWRBW": "https://upload.wikimedia.org/wikipedia/commons/thumb/2/26/SWR_Logo_2023.svg/960px-SWR_Logo_2023.svg.png",
        "SWRRP": "https://upload.wikimedia.org/wikipedia/commons/thumb/2/26/SWR_Logo_2023.svg/960px-SWR_Logo_2023.svg.png",
        "RBB": "https://upload.wikimedia.org/wikipedia/commons/thumb/e/ec/Rbb_Fernsehen_Logo_2017.08.svg/960px-Rbb_Fernsehen_Logo_2017.08.svg.png",
        "RBBFERNSEHEN": "https://upload.wikimedia.org/wikipedia/commons/thumb/e/ec/Rbb_Fernsehen_Logo_2017.08.svg/960px-Rbb_Fernsehen_Logo_2017.08.svg.png",
        "RBBBERLIN": "https://upload.wikimedia.org/wikipedia/commons/thumb/e/ec/Rbb_Fernsehen_Logo_2017.08.svg/960px-Rbb_Fernsehen_Logo_2017.08.svg.png",
        "RBBBRANDENBURG": "https://upload.wikimedia.org/wikipedia/commons/thumb/e/ec/Rbb_Fernsehen_Logo_2017.08.svg/960px-Rbb_Fernsehen_Logo_2017.08.svg.png",
        "COMEDYCENTRAL": "https://upload.wikimedia.org/wikipedia/commons/thumb/a/aa/Comedy_Central_2018.svg/960px-Comedy_Central_2018.svg.png",
        "NICKELODEON": "https://i.imgur.com/E84jnP8.png",
        "NICK": "https://i.imgur.com/E84jnP8.png",
        "DELUXEMUSIC": "https://i.imgur.com/HimuPPb.png",
        "DF1": "https://i.imgur.com/IOZICW5.png"
    ]

    nonisolated static func fallbackLogo(for name: String) -> URL? {
        var normalized = name.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in [" UHD", " FHD", " HD+", " HD", " SD"] where normalized.hasSuffix(suffix) {
            normalized = String(normalized.dropLast(suffix.count))
            break
        }
        let key = normalized.filter { $0.isLetter || $0.isNumber }
        return germanLogoURLs[key].flatMap { URL(string: $0) }
    }

    nonisolated static func artworkURL(_ raw: String, server: URL?) -> URL? {
        let value = raw.replacingOccurrences(of: "&amp;", with: "&")
        if let url = URL(string: value), let scheme = url.scheme?.lowercased(),
           (scheme == "http" || scheme == "https"), url.host != nil,
           url.user == nil, url.password == nil {
            return url
        }
        // Only resolve Tvheadend's own numeric cache IDs, not arbitrary local paths.
        let path = value.hasPrefix("/") ? String(value.dropFirst()) : value
        let prefix = "imagecache/"
        guard let server, path.hasPrefix(prefix),
              let id = Int(path.dropFirst(prefix.count)), id >= 0 else { return nil }
        return server.appending(path: "imagecache/\(id)")
    }

    /// The exact configured origin; never send artwork credentials to third-party hosts.
    nonisolated static func isServerArtwork(_ url: URL, server: URL) -> Bool {
        guard let scheme = server.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.scheme?.lowercased() == scheme,
              let host = server.host, url.host?.lowercased() == host.lowercased(),
              url.user == nil, url.password == nil else { return false }
        let defaultPort = scheme == "https" ? 443 : 80
        guard (server.port ?? defaultPort) == (url.port ?? defaultPort) else { return false }
        let prefix = server.appending(path: "imagecache").path + "/"
        guard url.path.hasPrefix(prefix), let id = Int(url.path.dropFirst(prefix.count)), id >= 0 else { return false }
        return true
    }

    nonisolated static func events(from grid: Any, server: URL? = nil) -> [TvheadendEvent] {
        ((grid as? [String: Any])?["entries"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let eventId = (entry["eventId"] as? NSNumber)?.intValue,
                  let channel = string(entry["channelUuid"]),
                  let start = (entry["start"] as? NSNumber)?.doubleValue,
                  let stop = (entry["stop"] as? NSNumber)?.doubleValue, stop > start,
                  let title = string(entry["title"]) else { return nil }
            var year: Int?
            if string(entry["episodeOnscreen"]) == nil, let value = (entry["copyright_year"] as? NSNumber)?.intValue, value > 0 {
                year = value
            }
            return TvheadendEvent(eventId: eventId, channelUUID: channel,
                                  start: Date(timeIntervalSince1970: start), stop: Date(timeIntervalSince1970: stop),
                                  title: title, subtitle: string(entry["subtitle"]),
                                  description: string(entry["description"]) ?? string(entry["summary"]),
                                  episode: string(entry["episodeOnscreen"]),
                                  seriesLink: string(entry["serieslinkUri"]),
                                  isNew: (entry["new"] as? NSNumber)?.boolValue ?? false,
                                  imageURL: string(entry["image"]).flatMap { artworkURL($0, server: server) },
                                  year: year)
        }
    }

    /// The first stream line of a ticket playlist, resolved against the server.
    nonisolated static func ticketURL(fromPlaylist data: Data, server: URL) -> URL? {
        String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("#") }
            .flatMap { URL(string: $0, relativeTo: server)?.absoluteURL }
    }

    nonisolated static func string(_ value: Any?) -> String? {
        guard let string = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !string.isEmpty else { return nil }
        return string
    }
}
