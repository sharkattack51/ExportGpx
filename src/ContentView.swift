import SwiftUI
import HealthKit
import CoreLocation
import Combine

// MARK: - Model

struct RunItem: Identifiable {
    let workout: HKWorkout
    var id: UUID { workout.uuid }
    var start: Date { workout.startDate }
    var duration: TimeInterval { workout.duration }
    var km: Double {
        workout.statistics(for: HKQuantityType(.distanceWalkingRunning))?
            .sumQuantity()?.doubleValue(for: .meterUnit(with: .kilo)) ?? 0
    }
    init(_ workout: HKWorkout) { self.workout = workout }

    // 開始日の0:00から終了日の翌日0:00の手前まで(終了日の夜に始めたランも含む)に開始したランを返す
    static func filter(_ runs: [RunItem], from start: Date, to end: Date) -> [RunItem] {
        let calendar = Calendar.current
        let lower = calendar.startOfDay(for: start)
        let upper = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: end)) ?? .distantFuture
        return runs.filter { $0.start >= lower && $0.start < upper }
    }
}

@MainActor
final class HealthModel: ObservableObject {
    private let store = HKHealthStore()
    @Published var runs: [RunItem] = []
    @Published var message = ""

    // 権限リクエスト + ランニング一覧の取得
    func load() async {
        guard HKHealthStore.isHealthDataAvailable() else {
            message = "この端末ではHealthKitが使えません"
            return
        }
        let read: Set<HKObjectType> = [
            HKObjectType.workoutType(),
            HKSeriesType.workoutRoute(),
            HKQuantityType(.distanceWalkingRunning)
        ]
        do {
            try await store.requestAuthorization(toShare: [], read: read)
            let descriptor = HKSampleQueryDescriptor(
                predicates: [.workout(HKQuery.predicateForWorkouts(with: .running))],
                sortDescriptors: [SortDescriptor(\.startDate, order: .reverse)]
            )
            let workouts = try await descriptor.result(for: store)
            runs = workouts.map(RunItem.init)
            message = runs.isEmpty ? "履歴が見つかりません(ヘルスケアの権限を確認してください)" : ""
        } catch {
            message = error.localizedDescription
        }
    }

    // 前回までの書き出しで一時フォルダに残った GPX と ZIP(UUID名のフォルダ)を削除する
    // 一時フォルダ直下を丸ごと消さないよう、このアプリが作ったものだけを対象にする
    func cleanTemporaryFiles() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: nil) else { return }
        for url in items where url.pathExtension == "gpx" || UUID(uuidString: url.lastPathComponent) != nil {
            try? fm.removeItem(at: url)
        }
    }

    // 指定したランをGPXファイルにして、書き出し先(既定は一時フォルダ)のURLを返す
    func writeGPX(
        for runs: [RunItem],
        into directory: URL = FileManager.default.temporaryDirectory
    ) async throws -> [URL] {
        var urls: [URL] = []
        let nameFormatter = DateFormatter()
        nameFormatter.locale = Locale(identifier: "en_US_POSIX")
        nameFormatter.dateFormat = "yyyyMMdd_HHmm"

        for (i, run) in runs.enumerated() {
            message = "書き出し中 \(i + 1)/\(runs.count)"
            var locations: [CLLocation] = []
            for route in try await fetchRoutes(for: run.workout) {
                locations += try await fetchLocations(for: route)
            }
            guard !locations.isEmpty else { continue } // 経路なし(屋内ランなど)はスキップ
            locations.sort { $0.timestamp < $1.timestamp }

            let name = nameFormatter.string(from: run.start)
            let url = directory.appendingPathComponent("\(name).gpx")
            try makeGPX(name: name, locations: locations).write(to: url, atomically: true, encoding: .utf8)
            urls.append(url)
        }
        message = ""
        return urls
    }

    // 指定したランをGPXにしてZIP(gpx.zip)にまとめ、そのURLを返す。経路のあるランがなければ nil
    // ZIPの中身は gpx/ フォルダ配下に yyyyMMdd_HHmm.gpx が並ぶ形
    func writeGPXZip(for runs: [RunItem]) async throws -> URL? {
        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let gpxDir = workDir.appendingPathComponent("gpx")
        try FileManager.default.createDirectory(at: gpxDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: gpxDir) } // ZIP化後は元のGPXフォルダを残さない

        let urls = try await writeGPX(for: runs, into: gpxDir)
        guard !urls.isEmpty else { return nil }

        message = "ZIPを作成中"
        let zipURL = workDir.appendingPathComponent("gpx.zip")
        try await makeZip(of: gpxDir, to: zipURL)
        message = ""
        return zipURL
    }

    // フォルダをZIPにして destination へ移動する(UIを止めないよう @concurrent で実行)
    // .forUploading はフォルダの中身をZIP化した一時ファイルを渡し、ブロックを抜けると消すため、ブロック内で移動する
    @concurrent
    private func makeZip(of directory: URL, to destination: URL) async throws {
        var coordinationError: NSError?
        var moveError: Error?
        NSFileCoordinator().coordinate(readingItemAt: directory, options: .forUploading, error: &coordinationError) { zipURL in
            do {
                try FileManager.default.moveItem(at: zipURL, to: destination)
            } catch {
                moveError = error
            }
        }
        if let error = coordinationError ?? moveError { throw error }
    }

    // ワークアウトに紐づく経路(HKWorkoutRoute)を取得
    private func fetchRoutes(for workout: HKWorkout) async throws -> [HKWorkoutRoute] {
        try await withCheckedThrowingContinuation { cont in
            let query = HKSampleQuery(
                sampleType: HKSeriesType.workoutRoute(),
                predicate: HKQuery.predicateForObjects(from: workout),
                limit: HKObjectQueryNoLimit,
                sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]
            ) { _, samples, error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: (samples as? [HKWorkoutRoute]) ?? [])
                }
            }
            store.execute(query)
        }
    }

    // 経路から位置情報(緯度経度・高度・時刻)を取得。分割して届くので done まで貯める
    private func fetchLocations(for route: HKWorkoutRoute) async throws -> [CLLocation] {
        try await withCheckedThrowingContinuation { cont in
            var all: [CLLocation] = []
            let query = HKWorkoutRouteQuery(route: route) { _, locs, done, error in
                if let error {
                    cont.resume(throwing: error)
                    return
                }
                all.append(contentsOf: locs ?? [])
                if done { cont.resume(returning: all) }
            }
            store.execute(query)
        }
    }

    private func makeGPX(name: String, locations: [CLLocation]) -> String {
        let iso = ISO8601DateFormatter()
        var lines = [
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
            "<gpx version=\"1.1\" creator=\"HealthRouteExporter\" xmlns=\"http://www.topografix.com/GPX/1/1\">",
            "<trk><name>\(name)</name><trkseg>"
        ]
        for l in locations {
            lines.append(
                "<trkpt lat=\"\(l.coordinate.latitude)\" lon=\"\(l.coordinate.longitude)\">"
                + "<ele>\(l.altitude)</ele><time>\(iso.string(from: l.timestamp))</time></trkpt>"
            )
        }
        lines.append("</trkseg></trk>")
        lines.append("</gpx>")
        return lines.joined(separator: "\n")
    }
}

// MARK: - View

struct ShareItem: Identifiable {
    let id = UUID()
    let urls: [URL]
}

struct ShareSheet: UIViewControllerRepresentable {
    let urls: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: urls, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

// 開始日・終了日を選び、期間内のランを書き出すシート
struct RangeExportSheet: View {
    let runs: [RunItem]
    let onExport: ([RunItem]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var start = Calendar.current.startOfDay(
        for: Calendar.current.date(byAdding: .day, value: -30, to: .now) ?? .now)
    @State private var end = Calendar.current.startOfDay(for: .now)

    private var selected: [RunItem] { RunItem.filter(runs, from: start, to: end) }

    var body: some View {
        NavigationStack {
            Form {
                DatePicker("開始日", selection: $start, in: ...end, displayedComponents: .date)
                DatePicker("終了日", selection: $end, in: start..., displayedComponents: .date)
                Text(selected.isEmpty ? "該当なし" : "該当 \(selected.count) 件")
                    .foregroundStyle(.secondary)
            }
            .navigationTitle("期間を指定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("書き出し") {
                        onExport(selected)
                        dismiss()
                    }
                    .disabled(selected.isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

struct ContentView: View {
    @StateObject private var model = HealthModel()
    @State private var shareItem: ShareItem?
    @State private var showRangeSheet = false

    var body: some View {
        NavigationStack {
            List(model.runs) { run in
                HStack {
                    VStack(alignment: .leading) {
                        Text(run.start.formatted(date: .abbreviated, time: .shortened))
                        Text(String(format: "%.2f km / %d分", run.km, Int(run.duration / 60)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("GPX") { Task { await export([run]) } }
                        .buttonStyle(.bordered)
                }
            }
            .navigationTitle("RUN履歴")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("期間を指定") { showRangeSheet = true }
                        .disabled(model.runs.isEmpty)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("すべて書き出し") { Task { await export(model.runs, asZip: true) } }
                        .disabled(model.runs.isEmpty)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if !model.message.isEmpty {
                    Text(model.message)
                        .font(.footnote)
                        .padding()
                        .frame(maxWidth: .infinity)
                        .background(.bar)
                }
            }
            .task { await model.load() }
            .sheet(item: $shareItem, onDismiss: { model.cleanTemporaryFiles() }) { ShareSheet(urls: $0.urls) }
            .sheet(isPresented: $showRangeSheet) {
                RangeExportSheet(runs: model.runs) { selected in
                    Task { await export(selected, asZip: true) }
                }
            }
        }
    }

    private func export(_ runs: [RunItem], asZip: Bool = false) async {
        model.cleanTemporaryFiles() // 前回分の残りを先に消す
        do {
            let urls: [URL]
            if asZip {
                urls = try await model.writeGPXZip(for: runs).map { [$0] } ?? []
            } else {
                urls = try await model.writeGPX(for: runs)
            }
            if urls.isEmpty {
                model.message = "GPS経路のある履歴がありませんでした"
            } else {
                shareItem = ShareItem(urls: urls)
            }
        } catch {
            model.message = error.localizedDescription
        }
    }
}
