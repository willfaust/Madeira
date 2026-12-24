// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation

/// Settings › Steam › Download server (download-region-picker).
///
/// Madeira's own Steam downloader asks Steam's content directory
/// (IContentServerDirectoryService/GetServersForSteamPipe) for servers near a
/// "cell id". Steam normally picks the cell from the sign-in. This lets the
/// person pick a region instead; Automatic keeps Steam's choice.
///
/// The choice is stored in the same key DepotDownloader.contentServers already
/// reads, env.MADEIRA_STEAM_CELL_ID in madeira.cfg, so no download code changes.
/// Cell ids are Valve's own; the list is the set known to exist (Steam's
/// Download Region menu shows more names than there are cells). Off switch:
/// env.MADEIRA_DOWNLOAD_REGION_PICKER = 0 hides the row (a cell id already in
/// madeira.cfg keeps working either way).
enum SteamDownloadRegion {
    struct Region { let cell: UInt32; let name: String }

    static let key = "env.MADEIRA_STEAM_CELL_ID"

    /// Cell ids Valve's content directory is known to serve, by city.
    static let all: [Region] = [
        Region(cell: 1, name: "Chicago"), Region(cell: 4, name: "London"), Region(cell: 5, name: "Frankfurt"),
        Region(cell: 14, name: "Paris"), Region(cell: 15, name: "Amsterdam"), Region(cell: 25, name: "São Paulo"),
        Region(cell: 31, name: "Seattle"), Region(cell: 32, name: "Japan"), Region(cell: 33, name: "Hong Kong"),
        Region(cell: 35, name: "Singapore"), Region(cell: 38, name: "Poland"), Region(cell: 40, name: "Madrid"),
        Region(cell: 50, name: "Atlanta"), Region(cell: 52, name: "Sydney"), Region(cell: 63, name: "Washington, DC"),
        Region(cell: 64, name: "Los Angeles"), Region(cell: 65, name: "Dallas–Fort Worth"), Region(cell: 66, name: "Stockholm"),
        Region(cell: 92, name: "Vienna"),
    ]

    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_DOWNLOAD_REGION_PICKER") }

    /// The cell id in madeira.cfg, or 0 for Automatic.
    static var chosen: UInt32 {
        guard let raw = MadeiraConfig.get(key), let v = UInt32(raw.trimmingCharacters(in: .whitespaces)) else { return 0 }
        return v
    }

    static func choose(_ cell: UInt32) {
        MadeiraConfig.set(key, cell == 0 ? nil : String(cell))
        SteamLog.event("[steam-cdn] download region set to \(cell == 0 ? "Automatic" : (all.first { $0.cell == cell }?.name ?? "cell \(cell)")) (cell \(cell))")
    }

    /// Picker values: 0 (Automatic), the known cells, and a cell already in madeira.cfg that is not on the list.
    static func choices(including current: UInt32) -> [UInt32] {
        var out: [UInt32] = [0] + all.map { $0.cell }
        if current != 0, !out.contains(current) { out.append(current) }
        return out
    }

    static func title(_ cell: UInt32) -> String {
        if cell == 0 { return "Automatic" }
        return all.first { $0.cell == cell }?.name ?? "Custom (cell \(cell))"
    }
}
