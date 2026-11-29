// SPDX-License-Identifier: Apache-2.0

import Cocoa

@main
struct PositionTests {
    static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        if !condition { fputs("FAIL: \(message)\n", stderr); failures += 1 }
    }

    static func testHeaderDrag() {
        let visible = NSScreen.screens.first!.visibleFrame
        var region = Region.defaultNewRegion(frame: NSRect(x: visible.minX + 200, y: visible.minY + 100, width: 280, height: 420))
        region.name = "拖动测试"; region.allowsCollapse = true; region.isCollapsed = true
        let controller = RegionWindowController(region: region, editMode: false)
        defer { controller.close() }
        var moves: [NSRect] = []
        var toggles = 0
        controller.onFrameChanged = { _, frame in moves.append(frame) }
        controller.onCollapseRequested = { _ in toggles += 1 }
        controller.onMacGridFrameRequested = { _, _, _ in check(false, "直接拖动不能吸附网格"); return .zero }
        let window = NSApp.windows.first { $0.title == "拖动测试 编辑层" }!
        let view = window.contentView as! RegionView
        let header = RegionLayout.visualCollisionFrame(for: region)
        let start = NSPoint(x: header.midX, y: header.midY)

        func send(_ type: NSEvent.EventType, _ global: NSPoint) {
            let event = NSEvent.mouseEvent(with: type,
                location: NSPoint(x: global.x - window.frame.minX, y: global.y - window.frame.minY),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)!
            switch type {
            case .leftMouseDown: view.mouseDown(with: event)
            case .leftMouseDragged: view.mouseDragged(with: event)
            default: view.mouseUp(with: event)
            }
        }

        send(.leftMouseDown, start); send(.leftMouseDragged, NSPoint(x: start.x + 2, y: start.y + 1))
        send(.leftMouseUp, NSPoint(x: start.x + 2, y: start.y + 1))
        check(moves.isEmpty && window.frame == region.frame, "单击或轻微抖动不移动")

        let end = NSPoint(x: start.x + 137, y: start.y + 53)
        send(.leftMouseDown, start)
        send(.leftMouseDragged, NSPoint(x: start.x + 60, y: start.y + 20))
        controller.updateEditInteractionPassthrough(at: end, desktopIconCenters: [], iconSize: 88, isOverControlWindow: false)
        check(!controller.editSurfaceIgnoresMouseEvents, "拖动中持续接收鼠标")
        send(.leftMouseDragged, end); send(.leftMouseUp, end)
        let expected = region.frame.offsetBy(dx: 137, dy: 53)
        check(moves == [expected], "非编辑模式拖标题后按松手位置保存一次：\(moves)")
        check(window.frame == expected && toggles == 0, "拖动不触发展开收起")

        moves = []
        var moved = region; moved.setFrame(expected)
        controller.update(with: moved)
        let movedHeader = RegionLayout.visualCollisionFrame(for: moved)
        let from = NSPoint(x: movedHeader.midX, y: movedHeader.midY)
        send(.leftMouseDown, from)
        let far = NSPoint(x: from.x, y: visible.maxY + 2000)
        send(.leftMouseDragged, far); send(.leftMouseUp, far)
        var landed = moved; landed.setFrame(moves.last ?? .zero)
        check(RegionLayout.visualCollisionFrame(for: landed).maxY <= visible.maxY + 0.5, "标题不能拖出屏幕顶部")

        moves = []
        controller.update(with: moved)
        let body = NSPoint(x: moved.frame.midX, y: moved.frame.midY)
        send(.leftMouseDown, body); send(.leftMouseDragged, NSPoint(x: body.x + 80, y: body.y))
        send(.leftMouseUp, NSPoint(x: body.x + 80, y: body.y))
        check(moves.isEmpty, "标题以外的区域不能拖动分区")

        var fixed = moved; fixed.allowsCollapse = false; fixed.isCollapsed = false
        controller.update(with: fixed)
        let fixedHeader = RegionLayout.headerRect(in: NSRect(origin: .zero, size: fixed.frame.size), region: fixed)
        controller.updateEditInteractionPassthrough(
            at: NSPoint(x: fixed.frame.minX + fixedHeader.midX, y: fixed.frame.minY + fixedHeader.midY),
            desktopIconCenters: [], iconSize: 88, isOverControlWindow: false)
        check(!controller.editSurfaceIgnoresMouseEvents, "不可收起的分区标题也能拖")
    }

    static func main() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fange-position-\(UUID())")
        let desktop = root.appendingPathComponent("Desktop")
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let gridKey = "usesMacDefaultGridGlobally"
        UserDefaults.standard.removeObject(forKey: gridKey)
        defer { UserDefaults.standard.removeObject(forKey: gridKey) }

        func makeApp(_ name: String, _ regions: [Region]) -> (AppDelegate, RegionStore) {
            let store = RegionStore(fileURL: root.appendingPathComponent("\(name).json"))
            store.replace(with: regions)
            let visibility = DesktopItemVisibility(
                journalURL: root.appendingPathComponent("\(name)-hidden.json"), desktopURL: desktop)
            return (AppDelegate(store: store, desktopVisibility: visibility), store)
        }
        func frames(_ store: RegionStore) -> [NSRect] { store.regions.map(\.frame) }

        // 两个收起的胶囊上下排列：上面那个展开后会盖住下面的标题。
        let metrics = FinderDesktopGridMetrics.current()
        let visible = NSScreen.screens.first!.visibleFrame
        var upper = Region.defaultNewRegion(frame: NSRect(x: visible.midX, y: visible.midY, width: 240, height: 400))
        upper.name = "上"; upper.usesMacDefaultGrid = true; upper.allowsCollapse = true; upper.isCollapsed = true
        upper.setFrame(RegionLayout.snappedMacGridFrame(
            near: upper.frame, region: upper, visibleFrame: visible, metrics: metrics))
        var lower = Region.defaultNewRegion(frame: upper.frame.offsetBy(dx: 0, dy: -metrics.pitch))
        lower.name = "下"; lower.usesMacDefaultGrid = true; lower.allowsCollapse = true; lower.isCollapsed = true

        UserDefaults.standard.set(true, forKey: gridKey)
        let (app, store) = makeApp("toggle", [upper, lower])
        app.loadAndApplyGlobalGridPreference()
        check(frames(store) == [upper.frame, lower.frame], "启动时收起的胶囊保持原位")
        app.mutateRegion(id: upper.id) { $0.isCollapsed = false }
        check(store.region(id: upper.id)!.frame == upper.frame, "固定展开不能移动自己：\(upper.frame) -> \(store.region(id: upper.id)!.frame)")
        check(store.region(id: lower.id)!.frame == lower.frame, "固定展开不能移动其他胶囊")
        app.mutateRegion(id: upper.id) { $0.isCollapsed = true }
        check(frames(store) == [upper.frame, lower.frame], "收起后位置不变")

        // 用户自由摆放（不对齐网格且互相重叠），重启后必须原样保留。
        var first = upper; first.isCollapsed = false
        first.setFrame(upper.frame.offsetBy(dx: -37, dy: -23))
        var second = lower; second.isCollapsed = false
        second.setFrame(lower.frame.offsetBy(dx: -11, dy: -19))
        let (relaunched, saved) = makeApp("relaunch", [first, second])
        relaunched.loadAndApplyGlobalGridPreference()
        check(frames(saved) == [first.frame, second.frame], "重启不能重排：\([first.frame, second.frame]) -> \(frames(saved))")

        // 移动一个胶囊：停在松手处，其他胶囊不动。
        let target = first.frame.offsetBy(dx: -53, dy: 29)
        relaunched.regionFrameChanged(id: first.id, frame: target)
        check(saved.region(id: first.id)!.frame == target, "移动后停在原处：\(target) -> \(saved.region(id: first.id)!.frame)")
        check(saved.region(id: second.id)!.frame == second.frame, "移动时其他胶囊不动")

        // 修改行数仍按网格重新计算大小。
        relaunched.mutateRegion(id: second.id) { $0.gridRows += 1 }
        check(saved.region(id: second.id)!.frame.size == RegionLayout.macGridFrameSize(for: saved.region(id: second.id)!),
              "修改网格行数后大小随网格更新")
        check(saved.region(id: first.id)!.frame == target, "修改一个分区不移动另一个")

        testHeaderDrag()

        guard failures == 0 else { exit(1) }
        print("position stability: PASS")
    }
}
