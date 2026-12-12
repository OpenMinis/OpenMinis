//
//  MirrorCatalog.swift
//  MinisApp
//
//  The package mirrors Minis knows for Alpine APK, Python pip and Node.js npm.
//  The speed test and its screens are Views/Rootfs/MirrorSpeedTestView.swift.
//

import SwiftUI

// MARK: - Data Model

enum MirrorCategory: String, CaseIterable, Identifiable {
    case alpine, pip, npm

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .alpine: return "Alpine APK"
        case .pip: return "Python pip"
        case .npm: return "Node.js npm"
        }
    }

    var systemImage: String {
        switch self {
        case .alpine: return "mountain.2"
        case .pip: return "shippingbox"
        case .npm: return "cube"
        }
    }

    var iconColor: Color {
        switch self {
        case .alpine: return .blue
        case .pip: return .green
        case .npm: return .red
        }
    }

    /// Relative path inside rootfs data/ for the config file.
    var configPath: String {
        switch self {
        case .alpine: return "etc/apk/repositories"
        case .pip: return "etc/pip/pip.conf"
        case .npm: return "root/.npmrc"
        }
    }
}

struct MirrorEntry: Identifiable, Hashable {
    let id: String          // unique key e.g. "alpine.tuna"
    let name: String
    let baseURL: String     // e.g. "https://mirrors.tuna.tsinghua.edu.cn/alpine/"
    let testURL: String     // full URL for HEAD request
    let category: MirrorCategory
    let region: String      // "China", "Europe", "Asia", "Global"
    let isOfficial: Bool

    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    static func == (lhs: MirrorEntry, rhs: MirrorEntry) -> Bool { lhs.id == rhs.id }
}

struct MirrorTestResult: Identifiable {
    let id = UUID()
    let mirror: MirrorEntry
    let latencyMs: Int?     // nil = failed/timeout
    let error: String?

    var isSuccess: Bool { latencyMs != nil }
}

// MARK: - Mirror Definitions

extension MirrorEntry {
    static let allMirrors: [MirrorEntry] = alpineMirrors + pipMirrors + npmMirrors

    // MARK: Alpine APK
    private static let alpineMirrors: [MirrorEntry] = {
        let base = "v3.21/main/aarch64/APKINDEX.tar.gz"
        func m(_ id: String, _ name: String, _ url: String, _ region: String, official: Bool = false) -> MirrorEntry {
            MirrorEntry(id: "alpine.\(id)", name: name, baseURL: url, testURL: url + base, category: .alpine, region: region, isOfficial: official)
        }
        return [
            m("official", "Official CDN", "https://dl-cdn.alpinelinux.org/alpine/", "Global", official: true),
            m("tuna", "Tsinghua TUNA", "https://mirrors.tuna.tsinghua.edu.cn/alpine/", "China"),
            m("aliyun", "Alibaba", "https://mirrors.aliyun.com/alpine/", "China"),
            m("ustc", "USTC", "https://mirrors.ustc.edu.cn/alpine/", "China"),
            m("huawei", "Huawei", "https://repo.huaweicloud.com/alpine/", "China"),
            m("tencent", "Tencent", "https://mirrors.cloud.tencent.com/alpine/", "China"),
            m("leaseweb", "LEASEWEB UK", "https://mirror.leaseweb.com/alpine/", "Europe"),
            m("rwth", "RWTH Germany", "https://ftp.halifax.rwth-aachen.de/alpine/", "Europe"),
            m("jaist", "JAIST Japan", "https://ftp.jaist.ac.jp/pub/Linux/alpine/", "Asia"),
            m("kakao", "Kakao Korea", "https://mirror.kakao.com/alpine/", "Asia"),
        ]
    }()

    // MARK: Python pip
    private static let pipMirrors: [MirrorEntry] = {
        func m(_ id: String, _ name: String, _ url: String, _ region: String, official: Bool = false) -> MirrorEntry {
            MirrorEntry(id: "pip.\(id)", name: name, baseURL: url, testURL: url, category: .pip, region: region, isOfficial: official)
        }
        return [
            m("official", "Official PyPI", "https://pypi.org/simple/", "Global", official: true),
            m("tuna", "Tsinghua TUNA", "https://pypi.tuna.tsinghua.edu.cn/simple/", "China"),
            m("aliyun", "Alibaba", "https://mirrors.aliyun.com/pypi/simple/", "China"),
            m("ustc", "USTC", "https://mirrors.ustc.edu.cn/pypi/web/simple/", "China"),
            m("huawei", "Huawei", "https://repo.huaweicloud.com/repository/pypi/simple/", "China"),
            m("tencent", "Tencent", "https://mirrors.cloud.tencent.com/pypi/simple/", "China"),
        ]
    }()

    // MARK: Node.js npm
    private static let npmMirrors: [MirrorEntry] = {
        func m(_ id: String, _ name: String, _ url: String, _ region: String, official: Bool = false) -> MirrorEntry {
            MirrorEntry(id: "npm.\(id)", name: name, baseURL: url, testURL: url, category: .npm, region: region, isOfficial: official)
        }
        return [
            m("official", "Official npm", "https://registry.npmjs.org/", "Global", official: true),
            m("npmmirror", "npmmirror", "https://registry.npmmirror.com/", "China"),
            m("huawei", "Huawei", "https://repo.huaweicloud.com/repository/npm/", "China"),
            m("tencent", "Tencent", "https://mirrors.cloud.tencent.com/npm/", "China"),
        ]
    }()

    static func mirrors(for category: MirrorCategory) -> [MirrorEntry] {
        allMirrors.filter { $0.category == category }
    }

    static func find(baseURL: String) -> MirrorEntry? {
        allMirrors.first { $0.baseURL == baseURL }
    }
}
