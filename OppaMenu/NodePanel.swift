import AppKit
import SwiftUI
import ApplicationServices

private struct Node: Identifiable {
    let name: String
    let host: String
    let port: Int
    var id: String { name }
    var endpoint: String { "\(host):\(port)" }
    var group: String { name.replacingOccurrences(of: "(?<=\\d)[A-Z]$", with: "", options: .regularExpression) }
}
private enum Region {
    static func code(_ name: String) -> String? {
        let prefix = String(name.uppercased().prefix(while: { !$0.isNumber })).trimmingCharacters(in: .whitespaces)
        let aliases = ["LA":"US","UK":"GB","HONG KONG":"HK","TAIWAN":"TW","SINGAPORE":"SG","KOREA":"KR","JAPAN":"JP","GERMANY":"DE","RUSSIA":"RU","FRANCE":"FR","THAILAND":"TH","CANADA":"CA","TURKEY":"TR","ARGENTINA":"AR","AUSTRALIA":"AU","INDIA":"IN","ITALY":"IT","VIETNAM":"VN","MALAYSIA":"MY","PHILIPPINES":"PH","INDONESIA":"ID","NIGERIA":"NG","MACAO":"MO","MEXICO":"MX","BRAZIL":"BR"]
        if let code = aliases[prefix] { return code }
        return prefix.count == 2 && prefix.allSatisfy({ $0.isASCII && $0.isLetter }) ? prefix : nil
    }

    static func flag(_ name: String) -> String {
        guard let code = code(name) else { return "🌐" }
        return code.unicodeScalars.compactMap { UnicodeScalar(127397 + $0.value) }.map(String.init).joined()
    }

    static func identity(_ name: String) -> String {
        let clean = name.trimmingCharacters(in:.whitespacesAndNewlines).uppercased()
        guard let country = code(clean), let digit = clean.firstIndex(where: { $0.isNumber }) else { return clean }
        return country + " " + clean[digit...]
    }

}

private enum NodeError: LocalizedError {
    case unavailable, invalid, permission, refresh, missingNode, unconfirmed, disconnect
    var errorDescription: String? {
        switch self {
        case .unavailable: return "请先打开 Oppa 并加载订阅"
        case .invalid: return "Oppa 返回的节点数据无法读取"
        case .permission: return "请在辅助功能设置中允许当前 OppaMenu 操作原版窗口"
        case .missingNode: return "原版窗口中未找到对应节点，请打开节点列表并清空搜索"
        case .disconnect: return "未找到 Oppa 的断开按钮，请打开原版窗口后重试"
        case .unconfirmed: return "Oppa 尚未确认选中该节点"
        case .refresh: return "Oppa 尚未确认订阅已刷新"
        }
    }
}

private enum LocalService {
    static func locate() throws -> URL {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-nP","-a","-c","oppatun","-iTCP","-sTCP:LISTEN","-Fpn"]
        p.standardOutput = pipe
        try p.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        var verified = false
        for line in output.split(separator:"\n") {
            if line.first == "p", let pid = Int32(line.dropFirst()) {
                var path = [CChar](repeating:0,count:4096)
                verified = proc_pidpath(pid,&path,UInt32(path.count)) > 0 && String(cString:path) == "/Applications/Oppa.app/Contents/Resources/native/oppatun"
            }
            if verified, line.hasPrefix("n127.0.0.1:"), let port = UInt16(line.dropFirst(11)) {
                return URL(string:"http://127.0.0.1:\(port)")!
            }
        }
        throw NodeError.unavailable
    }

    static func json(_ base: URL, _ path: String, body: [String:Any]? = nil) async throws -> [String:Any] {
        var request = URLRequest(url:base.appendingPathComponent(path))
        request.timeoutInterval = 8
        if let body { request.httpMethod = "POST"; request.setValue("application/json", forHTTPHeaderField:"Content-Type"); request.httpBody = try JSONSerialization.data(withJSONObject:body) }
        let (data,response) = try await URLSession.shared.data(for:request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, let result = try JSONSerialization.jsonObject(with:data) as? [String:Any] else { throw NodeError.invalid }
        return result
    }

    static func catalog(_ base: URL) async throws -> ([Node],Double,String,String) {
        let state = try await json(base,"api/documents/app-state")
        let all = try await json(base,"api/documents/nodes")
        guard let selection = state["selection"] as? [String:Any], let provider = selection["providerUUID"] as? String, let catalog = all[provider] as? [String:Any], let rows = catalog["data"] as? [[String:Any]] else {throw NodeError.invalid}
        var seen = Set<String>()
        let nodes = rows.compactMap { row -> Node? in
            guard row["protocol"] as? String == "sslhop", row["engines"] == nil, let name = row["remarks"] as? String, let host = row["host"] as? String, let value = row["port"], let port = Int(String(describing:value)), seen.insert(name.uppercased()).inserted else {return nil}
            return Node(name:name.uppercased(),host:host,port:port)
        }
        return (nodes,catalog["fetchedAt"] as? Double ?? 0,provider,selectedName(selection))
    }

    static func selectedName(_ selection: [String:Any]) -> String {
        guard let provider = selection["providerUUID"] as? String,
              let id = selection["connectionID"] as? String, id.hasPrefix(provider + " ") else { return "" }
        return String(id.dropFirst(provider.count + 1)).uppercased()
    }

    static func ping(_ base: URL,_ node: Node) async -> Int {
        let body:[String:Any] = ["targets":[["host":node.host,"port":node.port]],"timeoutMs":2000,"deadlineMs":5000]
        guard let reply = try? await json(base,"api/ping",body:body), let result = (reply["results"] as? [[String:Any]])?.first, let ms = result["rttMs"] as? Double, ms >= 0 else {return -1}
        return Int(ms.rounded())
    }
}

@MainActor
private func pressOppaButton(target: String? = nil, disconnect: Bool = false) throws {
    guard AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt" as CFString:true] as CFDictionary) else {throw NodeError.permission}
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier:"com.oppavpn.desktop").first(where:{$0.bundleURL?.path == "/Applications/Oppa.app"}) else {throw NodeError.unavailable}
    let root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetAttributeValue(root,"AXManualAccessibility" as CFString,kCFBooleanTrue)
    func value(_ el:AXUIElement,_ key:String)->CFTypeRef? {
        var out:CFTypeRef?
        AXUIElementCopyAttributeValue(el,key as CFString,&out)
        return out
    }
    var queue = [root], i = 0
    while i < queue.count && i < 2200 {
        let el = queue[i]; i += 1
        if value(el,kAXRoleAttribute) as? String == kAXButtonRole {
            let labels = [kAXTitleAttribute,kAXDescriptionAttribute,kAXHelpAttribute]
                .compactMap { value(el,$0) as? String }
            let matches = labels.contains { label in
                if disconnect {
                    let command = label.split(whereSeparator: { $0.isWhitespace }).first?.lowercased()
                    return command == "断开连接" || command == "disconnect"
                }
                guard let target else { return ["刷新","Refresh"].contains(label) }
                let parts = label.uppercased().split(whereSeparator: { $0.isWhitespace })
                return label.uppercased() == target || (parts.count >= 2 && parts.prefix(2).joined(separator:" ") == target)
            }
            if matches && AXUIElementPerformAction(el,kAXPressAction as CFString) == .success { return }
        }
        queue += value(el,kAXChildrenAttribute) as? [AXUIElement] ?? []
    }
    if disconnect { throw NodeError.disconnect }
    throw target == nil ? NodeError.refresh : NodeError.missingNode
}

@MainActor
final class NodeList: ObservableObject {
    @Published private var nodes:[Node] = []
    @Published var readings:[String:Int] = [:]
    @Published var busy = false
    @Published var message = ""
    @Published var selected = ""
    @Published var switching = false
    @Published var selectionMessage = ""
    @Published var tunnelConnected = false
    func disconnect() {
        guard tunnelConnected, !switching else { return }
        do {
            try pressOppaButton(disconnect: true)
            switching = true
            selectionMessage = "正在断开连接"
            Task {
                defer { switching = false }
                for _ in 0..<15 {
                    let state = await Task.detached { TunnelStatus.currentState() }.value
                    if state == "Disconnected" {
                        tunnelConnected = false
                        selectionMessage = "已断开连接"
                        return
                    }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                selectionMessage = "已请求断开，系统尚未确认"
            }
        } catch { selectionMessage = error.localizedDescription }
    }

    func isSelected(_ key: String, grouped: Bool) -> Bool {
        var current = Region.identity(selected)
        let target = Region.identity(key)
        if grouped && current.last?.isLetter == true { current.removeLast() }
        return current == target
    }

    func select(_ key: String, grouped: Bool) {
        guard !switching else { return }
        switching = true
        selectionMessage = "正在选择 " + key
        Task {
            defer { switching = false }
            do {
                let url = try await Task.detached { try LocalService.locate() }.value
                // In grouped mode prefer the fastest measured member when the original list is flat.
                let members = nodes.filter { grouped ? $0.group == key : $0.name == key }
                    .sorted { rank(readings[$0.endpoint]) < rank(readings[$1.endpoint]) }
                guard let member = members.first else { throw NodeError.missingNode }
                let exact = Region.identity(member.name)
                var pressedGroup = false
                do { try pressOppaButton(target: exact) }
                catch NodeError.missingNode where grouped {
                    try pressOppaButton(target: Region.identity(key))
                    pressedGroup = true
                }
                for _ in 0..<20 {
                    try await Task.sleep(nanoseconds: 250_000_000)
                    let state = try await LocalService.json(url,"api/documents/app-state")
                    guard let selection = state["selection"] as? [String:Any], selection["providerUUID"] as? String == provider else { throw NodeError.unconfirmed }
                    selected = LocalService.selectedName(selection)
                    if pressedGroup ? isSelected(key, grouped: true) : Region.identity(selected) == exact {
                        selectionMessage = "已选中 " + selected
                        return
                    }
                }
                throw NodeError.unconfirmed
            } catch { selectionMessage = error.localizedDescription }
        }
    }
    private var provider = ""
    private var frozen:[String:Int] = [:]
    private var running:UUID?
    private var visibleTask:Task<Void,Never>?
    private var measuring:Task<Void,Never>?
    func appear() {
        frozen = readings
        start(manual:false, opening:true)
        visibleTask?.cancel()
        visibleTask = Task { while !Task.isCancelled {
            try? await Task.sleep(nanoseconds:30_000_000_000)
            if !Task.isCancelled && !busy {start(manual:false)}
        } }
    }
    func disappear() {visibleTask?.cancel(); measuring?.cancel(); running=nil; busy=false}
    func start(manual:Bool, opening:Bool = false) {
        measuring?.cancel()
        let token = UUID(); running=token; busy=true
        measuring = Task {
            defer {if running==token {busy=false}}
            do {
                let url = try await Task.detached {try LocalService.locate()}.value
                var catalog = try await LocalService.catalog(url)
                try Task.checkCancellation()
                if manual {
                    let before=catalog.1
                    try pressOppaButton()
                    for _ in 0..<30 {
                        try await Task.sleep(nanoseconds:500_000_000)
                        catalog = try await LocalService.catalog(url)
                        if catalog.1 > before {break}
                    }
                    guard catalog.1 > before else {throw NodeError.refresh}
                }
                try Task.checkCancellation()
                if provider != catalog.2 {readings=[:]; frozen=[:]; provider=catalog.2}
                nodes=catalog.0
                if !switching { selected=catalog.3 }
                let previous=readings
                var seen=Set<String>()
                let unique=nodes.filter{seen.insert($0.endpoint).inserted}.sorted{rank(previous[$0.endpoint]) < rank(previous[$1.endpoint])}
                let sortNow=manual || opening || frozen.isEmpty
                if manual {readings=[:]; frozen=[:]}
                message="正在测速"
                await withTaskGroup(of:(String,Int).self) { group in
                    var work=unique.makeIterator()
                    func enqueue(_ n:Node){group.addTask{(n.endpoint,await LocalService.ping(url,n))}}
                    for _ in 0..<8 {if let n=work.next(){enqueue(n)}}
                    for await (key,ms) in group {
                        if Task.isCancelled || running != token {group.cancelAll(); break}
                        readings[key]=ms
                        if sortNow {frozen[key]=ms}
                        if let n=work.next(){enqueue(n)}
                    }
                }
                if running==token {message="已测 \(unique.count) 个目标"}
            } catch {if running==token {message=error.localizedDescription}}
        }
    }
    func rank(_ ms:Int?) -> Int {guard let ms, ms>=0 else{return Int.max};return ms}
    func rows(grouped:Bool)->[(key:String,ms:Int?)] {
        let groups=Dictionary(grouping:nodes,by:{grouped ? $0.group : $0.name})
        func best(_ list:[Node],_ source:[String:Int])->Int? {
            let values=list.compactMap{source[$0.endpoint]}
            return values.filter{$0>=0}.min() ?? (values.count==list.count ? -1:nil)
        }
        return groups.keys.sorted { a,b in
            let left=rank(best(groups[a]!,frozen)),right=rank(best(groups[b]!,frozen))
            return left==right ? a.localizedStandardCompare(b) == .orderedAscending : left<right
        }.map{($0,best(groups[$0]!,readings))}
    }
}

struct NodePanel: View {
    @ObservedObject var model:NodeList
    @State private var grouped=false
    let openOppa: ()->Void
    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {Text("节点延迟").font(.headline);Spacer();Toggle("分组",isOn:$grouped).toggleStyle(.switch)}
            ScrollView {LazyVStack(spacing:2) {
                ForEach(model.rows(grouped:grouped),id:\.key){row in
                    Button {
                        model.select(row.key, grouped: grouped)
                    } label: {
                        HStack {
                            if Region.code(row.key) == "TW" {
                                TaiwanFlag().frame(width:20,height:14).accessibilityHidden(true)
                            } else { Text(Region.flag(row.key)).frame(width:20).accessibilityHidden(true) }
                            Text(row.key)
                            if model.isSelected(row.key, grouped: grouped) { Image(systemName:"checkmark").foregroundStyle(.tint) }
                            Spacer()
                            Text(row.ms.map{$0<0 ? "超时":"\($0) ms"} ?? "—").monospacedDigit()
                            Circle().fill((row.ms ?? -1)>=0 ? Color.green:Color.secondary).frame(width:7,height:7)
                        }.padding(.vertical,4).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    .disabled(model.switching)
                    .help("选择 " + row.key)

                }
            }}
            if !model.selectionMessage.isEmpty { Text(model.selectionMessage).font(.caption) }
            Text(model.message).font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("断开连接") { model.disconnect() }.disabled(!model.tunnelConnected || model.switching)
                Button("刷新订阅并排序") { model.start(manual:true) }
                Spacer()
                Button("原版窗口",action:openOppa)
            }.controlSize(.small)
        }.padding()
    }
}

private struct TaiwanFlag: View {
    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 30, y: size.height / 20)
            context.fill(Path(CGRect(x:0,y:0,width:30,height:20)),with:.color(Color(red:0.996,green:0,blue:0)))
            context.fill(Path(CGRect(x:0,y:0,width:15,height:10)),with:.color(Color(red:0,green:0,blue:0.59)))
            let center = CGPoint(x:7.5,y:5)
            var rays = Path()
            for i in 0..<24 {
                let a = Double(i) * .pi / 12
                let radius: CGFloat = i.isMultiple(of:2) ? 3.75 : 1.95
                let point = CGPoint(x:center.x + sin(a)*radius,y:center.y - cos(a)*radius)
                if i==0 { rays.move(to:point) } else { rays.addLine(to:point) }
            }
            rays.closeSubpath()
            context.fill(rays,with:.color(.white))
            context.fill(Path(ellipseIn:CGRect(x:5.4,y:2.9,width:4.2,height:4.2)),with:.color(Color(red:0,green:0,blue:0.59)))
            context.fill(Path(ellipseIn:CGRect(x:5.625,y:3.125,width:3.75,height:3.75)),with:.color(.white))
        }
    }
}
