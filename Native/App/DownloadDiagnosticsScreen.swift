import SwiftUI

@MainActor struct DownloadDiagnosticsScreen: View {
    @AppStorage("downloads.diagnostics.v1") private var stored = Data()
    @State private var confirmClear = false
    var body: some View {
        let reports = (try? JSONDecoder().decode([DownloadReport].self, from: stored)) ?? []
        List {
            Section {
                if reports.isEmpty { Text("暂无记录。请重新下载一次，再回到这里查看。") }
                ForEach(reports) { report in
                    NavigationLink {
                        DownloadReportDetail(report: report)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: report.title)
                            Text(verbatim: report.result).font(.subheadline)
                            Text(report.time, style: .time).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } footer: { Text("最近 40 次下载尝试保存在本机。点开一条记录即可复制或分享。") }
        }.navigationTitle("下载诊断").toolbar {
            Button("清空") { confirmClear = true }.disabled(reports.isEmpty)
        }.confirmationDialog("清空本机下载日志？", isPresented: $confirmClear) {
            Button("清空日志", role: .destructive) { DownloadReports.clear() }
        }
    }
}
private struct DownloadReportDetail: View {
    let report: DownloadReport
    @State private var copied = false
    var body: some View {
        List {
            Section { Button(copied ? "已复制" : "复制本次日志") { UIPasteboard.general.string = report.text; copied = true }; ShareLink(item: report.text) { Label("分享本次日志", systemImage: "square.and.arrow.up") } }
            Section { Text(verbatim: report.text).font(.system(.footnote, design: .monospaced)).textSelection(.enabled) }
        }.navigationTitle("下载详情")
    }
}
