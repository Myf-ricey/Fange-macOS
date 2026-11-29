// SPDX-License-Identifier: Apache-2.0

import Cocoa

@main
struct InteractionExtrasTests {
    static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        if !condition { fputs("FAIL: \(message)\n", stderr); failures += 1 }
    }

    static func main() throws {
        _ = NSApplication.shared
        testFileDragTracker()
        testSpringOpen()
        testOcclusionPolicy()
        try testOcclusionInApp()
        testAlignment()
        guard failures == 0 else { exit(1) }
        print("interaction extras: PASS")
    }

    static func testFileDragTracker() {
        var tracker = FileDragTracker()
        tracker.mouseDown(changeCount: 5)
        tracker.mouseDragged(changeCount: 5, containsFiles: true)
        check(!tracker.isActive, "上次拖拽残留的剪贴板内容不能算拖文件")
        tracker.mouseDragged(changeCount: 6, containsFiles: false)
        check(!tracker.isActive, "拖文字不算拖文件")
        tracker.mouseDragged(changeCount: 6, containsFiles: true)
        check(tracker.isActive, "本次按下后出现文件才算")
        tracker.mouseUp()
        tracker.mouseDragged(changeCount: 7, containsFiles: true)
        check(!tracker.isActive, "没有按下记录时不判定")
    }

    static func collapsed(_ name: String, _ frame: NSRect) -> Region {
        var region = Region.defaultNewRegion(frame: frame)
        region.name = name; region.allowsCollapse = true; region.isCollapsed = true
        return region
    }

    static func testSpringOpen() {
        let region = collapsed("弹簧", NSRect(x: 300, y: 200, width: 280, height: 420))
        let controller = RegionWindowController(region: region, editMode: false)
        defer { controller.close() }
        let header = RegionLayout.visualCollisionFrame(for: region)
        let on = NSPoint(x: header.midX, y: header.midY)
        let away = NSPoint(x: region.frame.maxX + 200, y: region.frame.midY)
        func hover(_ point: NSPoint, _ now: TimeInterval, files: Bool) {
            controller.evaluateHover(at: point, now: now, buttonDown: true, draggingFiles: files, isTopmost: { _ in true })
        }
        hover(on, 0, files: false); hover(on, 1, files: false)
        check(!controller.isHoverPeeking, "按住鼠标但没拖文件时不展开")
        hover(on, 2, files: true); hover(on, 2.3, files: true)
        check(controller.isHoverPeeking, "拖着文件停在胶囊上要展开")
        let body = NSPoint(x: region.frame.midX, y: region.frame.midY)
        hover(body, 3, files: true); hover(body, 4, files: true)
        check(controller.isHoverPeeking, "拖到分区内容上保持展开")
        controller.updateEditInteractionPassthrough(at: body, desktopIconCenters: [], iconSize: 88, isOverControlWindow: false)
        check(!controller.editSurfaceIgnoresMouseEvents, "展开后的内容区能接收拖放")
        hover(away, 5, files: true); hover(away, 5.5, files: true)
        check(!controller.isHoverPeeking, "拖着文件离开后收起")
    }

    static func testOcclusionPolicy() {
        let a = UUID(), b = UUID(), c = UUID()
        func item(_ id: UUID, _ y: CGFloat, _ height: CGFloat, expanded: Bool = false,
                  peeking: Bool = false, order: Int = 0) -> RegionOcclusionPolicy.Item {
            .init(id: id, frame: NSRect(x: 0, y: y, width: 200, height: height),
                  isExpanded: expanded, isPeeking: peeking, order: order)
        }
        let header = item(b, 200, 36), far = item(c, 900, 36)
        check(RegionOcclusionPolicy.coveredIDs([item(a, 400, 36), header, far]).isEmpty, "全部收起时都显示")
        check(RegionOcclusionPolicy.coveredIDs([item(a, 0, 436, expanded: true), header, far]) == [b],
              "只隐藏被展开分区盖住的胶囊")
        check(RegionOcclusionPolicy.coveredIDs([item(a, 236, 300, expanded: true), header]).isEmpty, "边缘相接不隐藏")
        check(RegionOcclusionPolicy.coveredIDs([
            item(a, 0, 436, expanded: true, order: 9), item(b, 100, 436, expanded: true, peeking: true, order: 1),
        ]) == [a], "临时展开的分区优先于固定展开的")
        check(RegionOcclusionPolicy.coveredIDs([
            item(a, 0, 436, expanded: true, order: 1), item(b, 100, 436, expanded: true, order: 2),
        ]) == [a], "两个固定展开时后展开的优先")
        check(RegionOcclusionPolicy.coveredIDs([
            item(a, 0, 300, expanded: true, order: 3), item(b, 250, 300, expanded: true, order: 2),
            item(c, 500, 300, expanded: true, order: 1),
        ]) == [b], "已被隐藏的分区不能再盖住别人")
    }

    static func testOcclusionInApp() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fange-extras-\(UUID())")
        let desktop = root.appendingPathComponent("Desktop")
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let visible = NSScreen.screens.first!.visibleFrame
        let upper = collapsed("上层", NSRect(x: visible.minX + 300, y: visible.minY + 100, width: 280, height: 420))
        let lower = collapsed("下层", upper.frame.offsetBy(dx: 40, dy: -150))
        let store = RegionStore(fileURL: root.appendingPathComponent("r.json"))
        store.replace(with: [upper, lower])
        let app = AppDelegate(store: store, desktopVisibility: DesktopItemVisibility(
            journalURL: root.appendingPathComponent("h.json"), desktopURL: desktop))
        app.showRegionWindows()
        func isShown(_ name: String) -> Bool {
            NSApp.windows.contains { $0.title == "\(name) 编辑层" && $0.isVisible }
        }
        check(isShown("上层") && isShown("下层"), "收起时两个都显示")
        app.mutateRegion(id: upper.id) { $0.isCollapsed = false }
        check(isShown("上层") && !isShown("下层"), "固定展开后隐藏被盖住的胶囊")
        app.mutateRegion(id: upper.id) { $0.name = "上层" ; $0.opacity = 0.5 }
        check(!isShown("下层"), "配置刷新不能让被隐藏的胶囊重新出现")
        app.mutateRegion(id: upper.id) { $0.isCollapsed = true }
        check(isShown("上层") && isShown("下层"), "收起后恢复显示")
        check(store.regions.map(\.frame) == [upper.frame, lower.frame], "隐藏和恢复不移动分区")
    }

    static func testAlignment() {
        let visible = NSRect(x: 0, y: 0, width: 1920, height: 1100)
        let other = NSRect(x: 800, y: 600, width: 210, height: 36)
        func snap(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            let header = NSRect(x: x, y: y, width: 210, height: 36)
            let offset = RegionAlignment.offset(for: header, others: [other], visible: visible)
            return NSPoint(x: x + offset.x, y: y + offset.y)
        }
        check(snap(809, 300) == NSPoint(x: 800, y: 300), "靠近时左对齐")
        check(snap(809, 557) == NSPoint(x: 800, y: 552), "叠放时左对齐并保留 12 点间距")
        check(snap(1030, 607) == NSPoint(x: 1022, y: 600), "并排时顶部对齐并保留间距")
        check(snap(400, 300) == NSPoint(x: 400, y: 300), "离得远时不吸附")
        check(snap(1700, 1055) == NSPoint(x: 1698, y: 1052), "吸附到屏幕右上边距")

        let region = collapsed("对齐拖动", NSRect(x: 300, y: 200, width: 280, height: 420))
        let controller = RegionWindowController(region: region, editMode: false)
        defer { controller.close() }
        var saved: [NSRect] = []
        controller.onFrameChanged = { _, frame in saved.append(frame) }
        controller.alignDragFrame = { _, frame in frame.offsetBy(dx: 7, dy: 0) }
        let window = NSApp.windows.first { $0.title == "对齐拖动 编辑层" }!
        let view = window.contentView as! RegionView
        let header = RegionLayout.visualCollisionFrame(for: region)
        func drag(_ flags: NSEvent.ModifierFlags) {
            let start = NSPoint(x: header.midX, y: header.midY)
            var origin = start
            for (type, point) in [(NSEvent.EventType.leftMouseDown, start),
                                  (.leftMouseDragged, NSPoint(x: start.x + 50, y: start.y)),
                                  (.leftMouseUp, NSPoint(x: start.x + 50, y: start.y))] {
                origin = point
                let event = NSEvent.mouseEvent(with: type,
                    location: NSPoint(x: origin.x - window.frame.minX, y: origin.y - window.frame.minY),
                    modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1)!
                if type == .leftMouseDown { view.mouseDown(with: event) }
                else if type == .leftMouseDragged { view.mouseDragged(with: event) }
                else { view.mouseUp(with: event) }
            }
        }
        drag([])
        check(saved.last == region.frame.offsetBy(dx: 57, dy: 0), "松手保存对齐后的位置：\(saved)")
        controller.update(with: region); saved = []
        drag(.option)
        check(saved.last == region.frame.offsetBy(dx: 50, dy: 0), "按住 Option 不吸附：\(saved)")
    }
}
