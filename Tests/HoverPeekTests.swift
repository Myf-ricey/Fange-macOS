// SPDX-License-Identifier: Apache-2.0

import Cocoa

@main
struct HoverPeekTests {
    static func check(_ condition: Bool, _ message: String) {
        guard condition else { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }

    static func main() {
        _ = NSApplication.shared
        testState()
        testController()
        print("hover peek: PASS")
    }

    static func testState() {
        var state = HoverPeekState()
        func step(_ now: TimeInterval, header: Bool = false, inside: Bool = false,
                  down: Bool = false, hold: Bool = false) {
            state.update(now: now, overHeader: header, insideExpanded: inside, buttonDown: down, holdOpen: hold)
        }
        step(0, header: true)
        check(!state.isPeeking && state.needsTicking, "刚移上去只开始计时")
        step(0.1)
        check(!state.needsTicking, "快速划过要取消计时")
        step(1, header: true); step(1.3, header: true)
        check(state.isPeeking, "停留后展开")
        step(2, inside: true)
        check(state.isPeeking, "在展开区域内保持展开")
        step(3); step(3.2)
        check(state.isPeeking, "短暂移出不收起")
        step(3.3, inside: true); step(3.5); step(3.8)
        check(state.isPeeking, "移回后重新计时")
        step(4)
        check(!state.isPeeking, "离开超过延时后收起")
        step(5, header: true, down: true); step(6, header: true, down: true)
        check(!state.isPeeking, "按住鼠标时不展开")
        step(7, header: true); step(7.3, header: true)
        step(8, down: true); step(9, down: true)
        check(state.isPeeking, "拖动中保持展开")
        step(10, hold: true); step(11, hold: true)
        check(state.isPeeking, "菜单、重命名或预览时保持展开")
        state.reset(blockUntilExit: true)
        step(12, header: true); step(13, header: true)
        check(!state.isPeeking, "手动收起后鼠标未移开不能重新展开")
        step(14); step(15, header: true); step(15.3, header: true)
        check(state.isPeeking, "移开再移回可以展开")
    }

    static func testController() {
        var region = Region.defaultNewRegion(frame: NSRect(x: 200, y: 200, width: 280, height: 420))
        region.allowsCollapse = true
        region.isCollapsed = true
        let controller = RegionWindowController(region: region, editMode: false)
        defer { controller.close() }
        var saves = 0
        controller.onFrameChanged = { _, _ in saves += 1 }
        controller.onCollapseRequested = { _ in saves += 1 }

        let header = RegionLayout.visualCollisionFrame(for: region)
        let onHeader = NSPoint(x: header.midX, y: header.midY)
        let body = NSPoint(x: region.frame.midX, y: region.frame.midY)
        let outside = NSPoint(x: region.frame.maxX + 200, y: region.frame.midY)
        check(!header.contains(body), "测试点必须在收起标题之外")
        func hover(_ point: NSPoint, _ now: TimeInterval, topmost: Bool = true) {
            controller.evaluateHover(at: point, now: now, buttonDown: false, isTopmost: { _ in topmost })
        }

        hover(onHeader, 0, topmost: false); hover(onHeader, 1, topmost: false)
        check(!controller.isHoverPeeking, "被其他窗口盖住时不展开")
        hover(body, 2); hover(body, 3)
        check(!controller.isHoverPeeking, "收起时分区主体位置不触发")

        hover(onHeader, 4); hover(onHeader, 4.3)
        check(controller.isHoverPeeking && !controller.region.isCollapsed, "悬停后画面展开")
        check(controller.region.frame == region.frame, "位置和大小保持不变")

        controller.update(with: region)
        check(controller.isHoverPeeking && !controller.region.isCollapsed, "配置刷新不打断临时展开")

        hover(body, 5)
        check(controller.isHoverPeeking, "移到分区内容上保持展开")
        hover(outside, 6); hover(outside, 6.5)
        check(!controller.isHoverPeeking && controller.region.isCollapsed, "离开后收起")
        check(saves == 0, "悬停不能触发保存或重新定位")

        hover(onHeader, 7); hover(onHeader, 7.3)
        var pinned = region; pinned.isCollapsed = false
        controller.update(with: pinned)
        check(!controller.isHoverPeeking && !controller.region.isCollapsed, "点击固定后保持展开")
        hover(outside, 8); hover(outside, 9)
        check(!controller.region.isCollapsed, "固定展开后移开不收起")
        controller.update(with: region)
        hover(onHeader, 10); hover(onHeader, 11)
        check(!controller.isHoverPeeking, "手动收起后不立即重新展开")

        hover(outside, 12); hover(onHeader, 13); hover(onHeader, 13.3)
        controller.setEditMode(true)
        check(!controller.isHoverPeeking && controller.region.isCollapsed, "进入编辑模式收回临时展开")
        hover(onHeader, 14); hover(onHeader, 15)
        check(!controller.isHoverPeeking, "编辑模式不触发悬停")
    }
}
