// SPDX-License-Identifier: AGPL-3.0-or-later
// 听歌报告：本机真实收听记录的汇总（周 / 月 / 年），含收听热力图。
// 数据只存在本机，不上传；没有记录时如实显示空状态，不造假数据。

import SwiftUI

struct ListeningReportView: View {
    @ObservedObject private var store = ListeningHistoryStore.shared
    @State private var period: ListeningPeriod = .week
    @State private var confirmsClear = false

    private var summary: ListeningReportSummary {
        ListeningReportSummary.make(entries: store.entries, period: period)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Picker("周期", selection: $period) {
                    ForEach(ListeningPeriod.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)

                if summary.isEmpty {
                    emptyState
                } else {
                    headline
                    heatmapSection
                    hourSection
                    topSongsSection
                    topArtistsSection
                }

                Button(role: .destructive) {
                    confirmsClear = true
                } label: {
                    Label("清空听歌记录", systemImage: "trash")
                }
                .disabled(store.entries.isEmpty)
            }
            .padding(16)
        }
        .navigationTitle("听歌报告")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .confirmationDialog("清空全部听歌记录？此操作不可恢复。",
                            isPresented: $confirmsClear, titleVisibility: .visible) {
            Button("清空", role: .destructive) { store.clearAll() }
            Button("取消", role: .cancel) {}
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "chart.bar.xaxis")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
            Text("\(period.title)还没有听歌记录")
                .font(.headline)
            Text("在Meowlody里听歌后，这里会按真实收听时长生成报告。记录只保存在本机。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    private var headline: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(summary.period.reportTitle)
                .font(.title2.bold())
            Text(period.rangeTitle())
                .font(.subheadline)
                .foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                statCard("收听时长", Self.durationText(summary.totalSeconds))
                statCard("播放次数", "\(summary.plays) 次")
                statCard("听过歌曲", "\(summary.distinctSongs) 首")
                statCard("听过歌手", "\(summary.distinctArtists) 位")
                statCard("活跃天数", "\(summary.activeDays) 天")
                statCard("完整听完", "\(summary.completedPlays) 次")
            }
            if let peak = summary.peakHour {
                Label("最常在 \(peak) 点听歌", systemImage: "clock")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func statCard(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.bold()).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
    }

    /// 收听热力图：最近 15 周、每格一天，颜色深浅 = 当天收听时长。
    private var heatmapSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("收听热力图").font(.headline)
            ListeningHeatmap(daySeconds: summary.daySeconds)
            HStack(spacing: 4) {
                Text("少").font(.caption2).foregroundStyle(.secondary)
                ForEach(0..<5, id: \.self) { level in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(ListeningHeatmap.color(level: level))
                        .frame(width: 10, height: 10)
                }
                Text("多").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private var hourSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("一天里什么时候听").font(.headline)
            let peak = max(summary.hourSeconds.max() ?? 0, 1)
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(0..<24, id: \.self) { hour in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color(red: 0.102, green: 0.431, blue: 0.878)
                            .opacity(summary.hourSeconds[hour] > 0 ? 0.9 : 0.15))
                        .frame(height: max(3, 56 * summary.hourSeconds[hour] / peak))
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 56, alignment: .bottom)
            HStack {
                Text("0 点").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Text("12 点").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Text("23 点").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private var topSongsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("最常听的歌").font(.headline)
            ForEach(Array(summary.topSongs.enumerated()), id: \.element.id) { index, song in
                HStack(spacing: 12) {
                    Text("\(index + 1)")
                        .font(.headline).monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 24)
                    CachedAsyncImage(url: song.artworkURL.flatMap(URL.init(string:))) {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.primary.opacity(0.08))
                            .overlay { Image(systemName: "music.note").foregroundStyle(.secondary) }
                    }
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(song.title).lineLimit(1)
                        Text(song.artistNames)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Text("\(song.plays) 次")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
        }
    }

    private var topArtistsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("最常听的歌手").font(.headline)
            ForEach(Array(summary.topArtists.enumerated()), id: \.element.id) { index, artist in
                HStack {
                    Text("\(index + 1)")
                        .font(.headline).monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 24)
                    Text(artist.name).lineLimit(1)
                    Spacer()
                    Text("\(Self.durationText(artist.seconds)) · \(artist.plays) 次")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
        }
    }

    static func durationText(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "\(max(minutes, 1)) 分钟" }
        return "\(minutes / 60) 小时 \(minutes % 60) 分"
    }
}

/// GitHub-style contribution grid over the last 15 weeks (columns) by
/// weekday (rows), driven only by real recorded days.
struct ListeningHeatmap: View {
    let daySeconds: [Date: TimeInterval]

    private static let weeks = 15

    static func color(level: Int) -> Color {
        let blue = Color(red: 0.102, green: 0.431, blue: 0.878) // #1A6EE0
        switch level {
        case 0: return Color.primary.opacity(0.07)
        case 1: return blue.opacity(0.25)
        case 2: return blue.opacity(0.45)
        case 3: return blue.opacity(0.70)
        default: return blue
        }
    }

    private func level(for seconds: TimeInterval) -> Int {
        switch seconds {
        case ..<1: return 0
        case ..<900: return 1       // < 15 分钟
        case ..<2700: return 2      // < 45 分钟
        case ..<5400: return 3      // < 90 分钟
        default: return 4
        }
    }

    var body: some View {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        // Monday of the current week, then back (weeks - 1) weeks.
        let weekday = calendar.component(.weekday, from: today) // 1 = Sunday
        let daysSinceMonday = (weekday + 5) % 7
        let thisMonday = calendar.date(byAdding: .day, value: -daysSinceMonday, to: today) ?? today
        let start = calendar.date(byAdding: .day, value: -7 * (Self.weeks - 1), to: thisMonday) ?? today
        return HStack(alignment: .top, spacing: 3) {
            ForEach(0..<Self.weeks, id: \.self) { week in
                VStack(spacing: 3) {
                    ForEach(0..<7, id: \.self) { day in
                        let date = calendar.date(byAdding: .day, value: week * 7 + day, to: start) ?? start
                        RoundedRectangle(cornerRadius: 2)
                            .fill(date > today
                                ? Color.clear
                                : Self.color(level: level(for: daySeconds[date] ?? 0)))
                            .aspectRatio(1, contentMode: .fit)
                    }
                }
            }
        }
        .accessibilityLabel("收听热力图，最近 \(Self.weeks) 周")
    }
}
