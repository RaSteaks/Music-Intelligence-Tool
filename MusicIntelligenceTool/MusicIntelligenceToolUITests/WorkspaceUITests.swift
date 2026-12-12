import XCTest

final class WorkspaceUITests: XCTestCase {
    @MainActor func testSavingComparisonBoundsKeepsManualSyncPoint() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = XCUIApplication()
        app.launchEnvironment["MIT_LIBRARY"] = directory.path
        app.launchEnvironment["MIT_RUNTIME"] = directory.path
        app.launchEnvironment["MIT_MCP_PORT"] = "0"
        app.launch()
        defer { app.terminate() }
        openStudy(in: app)
        app.descendants(matching: .any).matching(identifier: "analyzeMenu").firstMatch.click()
        app.menuItems["同曲两段对照…"].click()
        let sheet = app.sheets.firstMatch
        let create = sheet.buttons["保存人工对应"]
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        create.click()
        let adjust = sheet.descendants(matching: .any).matching(identifier: "调整").firstMatch
        adjust.click()
        app.menuItems["设片段内同步点"].click()
        sheet.buttons["保存"].click()
        XCTAssertTrue(sheet.staticTexts["已保存人工同步点。"].waitForExistence(timeout: 5))

        let track = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("analysis.json").path) })
        struct Record: Decodable {
            struct Comparison: Decodable {
                struct Passage: Decodable {
                    struct Anchor: Decodable, Equatable { let a: Double; let b: Double; let manual: Bool? }
                    let id: String
                    let anchors: [Anchor]
                }
                let passages: [Passage]
            }
            let revision: Int
            let versionComparisons: [Comparison]
        }
        func read() throws -> Record {
            try JSONDecoder().decode(Record.self, from: Data(contentsOf: track.appendingPathComponent("analysis.json")))
        }
        let before = try read()
        let passage = try XCTUnwrap(before.versionComparisons.first?.passages.first)
        XCTAssertEqual(passage.anchors.count, 1)
        XCTAssertEqual(passage.anchors.first?.manual, true)
        adjust.click()
        app.menuItems["修改对应区间"].click()
        sheet.buttons["保存区间修改"].click()
        XCTAssertTrue(sheet.staticTexts["已保存对应区间。"].waitForExistence(timeout: 5))
        let after = try read()
        let edited = try XCTUnwrap(after.versionComparisons.first?.passages.first)
        XCTAssertGreaterThan(after.revision, before.revision)
        XCTAssertEqual(edited.id, passage.id)
        XCTAssertEqual(edited.anchors, passage.anchors)
    }

    @MainActor func testEveryCatalogCategoryOffersRecordActions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = XCUIApplication()
        app.launchArguments += ["-reviewAutoAudition", "NO"]
        app.launchEnvironment["MIT_LIBRARY"] = directory.path
        app.launchEnvironment["MIT_RUNTIME"] = directory.path
        app.launchEnvironment["MIT_MCP_PORT"] = "0"
        app.launch()
        defer { app.terminate() }
        openStudy(in: app)
        XCTAssertTrue(app.buttons["加歌词"].waitForExistence(timeout: 10))
        app.terminate()

        // Seed saved records in the isolated library; no models or external services are needed.
        let track = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("analysis.json").path) })
        let file = track.appendingPathComponent("analysis.json")
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let cases = [("lyric", "lyric", "歌词"), ("note", "note", "注释"), ("emotion", "emotion", "情绪"),
                     ("chord", "chord", "和弦"), ("insight", "insight", "解读"), ("loudness", "loudness", "响度"),
                     ("event", "event", "声部活动"), ("rhythm", "tempo", "局部速度"),
                     ("repetition", "repetition", "重复片段"), ("melody", "melody_note", "旋律音符"),
                     ("models", "insight", "解读")]
        let fixtures: [[String: Any]] = cases.map { category, kind, title in
            var fields: [String: Any] = ["label": ["suggested": title]]
            if category == "models" {
                fields["label"] = ["suggested": title, "origin": ["runID": "comparison", "provider": "fixture",
                    "model": "fixture", "evidenceIDs": [], "uncertainty": "", "stale": false]]
            }
            return ["id": "fixture-" + category, "kind": kind, "start": 2, "end": category == "note" ? 2 : 4,
                    "source": "fixture", "startConfirmed": false, "endConfirmed": false, "fields": fields, "metrics": [:]]
        }
        let sections = try XCTUnwrap(record["marks"] as? [[String: Any]])
        record["marks"] = sections + fixtures
        record["cloudBatches"] = [["id": "comparison-batch", "createdAt": 0, "ranges": [["start": 2, "end": 4]],
            "audioSources": [], "maximumRequests": 2, "submittedRequests": 2, "runIDs": ["comparison"], "status": "完成", "mode": "models"]]
        try JSONSerialization.data(withJSONObject: record).write(to: file, options: .atomic)
        app.launch()
        openStudy(in: app)
        for (category, _, title) in cases {
            chooseCategory(category, in: app)
            let row = app.descendants(matching: .any).matching(identifier: "catalogItem-fixture-" + category).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 3))
            row.rightClick()
            XCTAssertTrue(app.menuItems["定位并校对"].exists)
            XCTAssertEqual(app.menuItems["循环试听"].isEnabled, category != "note")
            if category == "lyric" {
                app.menuItems["定位并校对"].click()
                XCTAssertEqual(app.staticTexts["playheadTime"].value as? String, "00:02.00")
                XCTAssertEqual(app.textFields["rangeStart"].value as? String, "2.000")
                row.rightClick()
                app.menuItems["循环试听"].click()
                let points = app.descendants(matching: .any).matching(identifier: "cuePoints").firstMatch
                XCTAssertEqual(points.value as? String, "设置选区")
                XCTAssertTrue(app.staticTexts["循环试听 · 00:02.00–00:04.00"].exists)
                app.buttons["播放或暂停"].click()
                row.rightClick()
            }
            let delete = app.menuItems["删除" + title]
            XCTAssertTrue(delete.isEnabled)
            if category == "emotion" {
                let screenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
                screenshot.name = "目录统一右键菜单"; screenshot.lifetime = .keepAlways
                add(screenshot)
            }
            if category == "note" {
                app.typeKey(.escape, modifierFlags: [])
                row.click()
                app.typeKey(.delete, modifierFlags: [])
            } else {
                delete.click()
            }
            XCTAssertFalse(row.exists)
        }
        chooseCategory("section", in: app)
        for section in sections.dropLast() {
            let id = try XCTUnwrap(section["id"] as? String)
            app.descendants(matching: .any).matching(identifier: "catalogItem-" + id).firstMatch.rightClick()
            app.menuItems["删除分段"].click()
        }
        let lastID = try XCTUnwrap(sections.last?["id"] as? String)
        app.descendants(matching: .any).matching(identifier: "catalogItem-" + lastID).firstMatch.rightClick()
        XCTAssertFalse(app.menuItems["删除分段"].isEnabled)
        app.typeKey(.escape, modifierFlags: [])
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let marks = try XCTUnwrap(saved["marks"] as? [[String: Any]])
        XCTAssertEqual(marks.compactMap { $0["id"] as? String }, [lastID])
    }

    @MainActor func testLyricContextMenuDeletesClickedRowAndSupportsUndo() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = XCUIApplication()
        app.launchArguments += ["-reviewAutoAudition", "NO"]
        app.launchEnvironment["MIT_LIBRARY"] = directory.path
        app.launchEnvironment["MIT_RUNTIME"] = directory.path
        app.launchEnvironment["MIT_MCP_PORT"] = "0"
        app.launch()
        defer { app.terminate() }
        openStudy(in: app)
        XCTAssertTrue(app.buttons["加歌词"].waitForExistence(timeout: 10))
        app.buttons["加歌词"].click()
        let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "catalogItem-"))
        XCTAssertEqual(rows.count, 1)
        let firstID = rows.firstMatch.identifier
        app.buttons["加歌词"].click()
        XCTAssertEqual(rows.count, 2)
        let secondID = try XCTUnwrap(rows.allElementsBoundByIndex.first { $0.identifier != firstID }?.identifier)
        let first = app.descendants(matching: .any).matching(identifier: firstID).firstMatch
        let second = app.descendants(matching: .any).matching(identifier: secondID).firstMatch
        second.click()
        // Right-click the unselected row, including the trailing blank part of its hit area.
        first.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).rightClick()
        let delete = app.menuItems["删除歌词"]
        XCTAssertTrue(delete.waitForExistence(timeout: 3))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "歌词右键删除菜单"; screenshot.lifetime = .keepAlways
        add(screenshot)
        delete.click()
        XCTAssertFalse(first.exists)
        XCTAssertTrue(second.exists)
        app.typeKey("z", modifierFlags: .command)
        XCTAssertTrue(first.waitForExistence(timeout: 3))
        first.rightClick()
        app.menuItems["删除歌词"].click()
        app.terminate(); app.launch()
        openStudy(in: app)
        XCTAssertTrue(app.buttons["catalogCategory-lyric"].waitForExistence(timeout: 10))
        app.buttons["catalogCategory-lyric"].click()
        XCTAssertFalse(first.exists)
        XCTAssertTrue(second.waitForExistence(timeout: 3))
        second.rightClick()
        app.menuItems["删除歌词"].click()
        XCTAssertTrue(app.staticTexts["逐句试听、填写与校对歌词"].waitForExistence(timeout: 3))
    }

    @MainActor func testScrubSelectEditAndReopen() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = XCUIApplication()
        app.launchArguments = ["-cueInShortcut", "i", "-cueOutShortcut", "o"]
        app.launchArguments += ["-reviewAutoAudition", "NO"]
        app.launchEnvironment["MIT_LIBRARY"] = directory.path
        app.launchEnvironment["MIT_RUNTIME"] = directory.path
        app.launchEnvironment["MIT_MCP_PORT"] = "0"
        app.launch()
        defer { app.terminate() }
        openStudy(in: app)
        let waveform = app.descendants(matching: .any).matching(identifier: "waveform").firstMatch
        XCTAssertTrue(waveform.waitForExistence(timeout: 10))
        let ruler = waveform.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0)).withOffset(CGVector(dx: 0, dy: 10))
        let width = waveform.frame.width
        let first = ruler.withOffset(CGVector(dx: width * 0.25, dy: 0))
        let second = ruler.withOffset(CGVector(dx: width * 0.5, dy: 0))
        first.click()
        app.typeKey("o", modifierFlags: [])
        let points = app.descendants(matching: .any).matching(identifier: "cuePoints").firstMatch
        let firstReadout = try XCTUnwrap(points.value as? String)
        XCTAssertTrue(firstReadout.hasPrefix("入 00:00.00   出 "), firstReadout)
        let firstExit = try XCTUnwrap(firstReadout.components(separatedBy: "   出 ").last)
        first.press(forDuration: 0.1, thenDragTo: second)
        XCTAssertEqual(points.value as? String, firstReadout)
        let secondTime = try XCTUnwrap(app.staticTexts["playheadTime"].value as? String)
        XCTAssertEqual(try seconds(from: secondTime), 24, accuracy: 0.1)
        app.typeKey("o", modifierFlags: [])
        XCTAssertEqual(points.value as? String, "入 \(firstExit)   出 \(secondTime)")
        let handle = app.descendants(matching: .any).matching(identifier: "mainWaveHeightHandle").firstMatch
        XCTAssertTrue(handle.waitForExistence(timeout: 3))
        handle.doubleClick()
        let automaticY = handle.frame.midY
        // The handle moves with the pointer. Resolve its current center before each drag,
        // then keep both coordinates fixed relative to the window throughout the gesture.
        func dragHandle(by dy: CGFloat) {
            let window = app.windows.firstMatch
            let frame = handle.frame
            let origin = window.frame.origin
            let grip = window.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: frame.midX - origin.x, dy: frame.midY - origin.y))
            grip.press(forDuration: 0.1, thenDragTo: grip.withOffset(CGVector(dx: 0, dy: dy)),
                       withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        dragHandle(by: -60)
        XCTAssertEqual(handle.frame.midY, automaticY - 60, accuracy: 4)
        dragHandle(by: 25)
        XCTAssertEqual(handle.frame.midY, automaticY - 35, accuracy: 4)
        XCTAssertEqual(app.staticTexts["playheadTime"].value as? String, secondTime)
        XCTAssertEqual(points.value as? String, "入 \(firstExit)   出 \(secondTime)")
        let resizedOffset = handle.frame.midY - waveform.frame.minY
        let end = app.textFields["rangeEnd"]
        XCTAssertTrue(end.waitForExistence(timeout: 5))
        end.click(); end.typeKey("a", modifierFlags: .command); end.typeText("11.50")
        app.buttons["applyRange"].click()
        XCTAssertTrue(app.staticTexts["00:11.50"].firstMatch.waitForExistence(timeout: 5))
        app.terminate(); app.launch()
        openStudy(in: app)
        XCTAssertTrue(end.waitForExistence(timeout: 10))
        XCTAssertEqual(end.value as? String, "11.500")
        XCTAssertEqual(handle.frame.midY - waveform.frame.minY, resizedOffset, accuracy: 2)
        handle.doubleClick()
        XCTAssertEqual(handle.frame.midY, automaticY, accuracy: 2)
        // Panning the zoomed waveform and dragging its overview both move the same viewport.
        app.sliders["时间轴缩放"].coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5)).click()
        let navigator = app.sliders["滚动时间轴"]
        XCTAssertTrue(navigator.waitForExistence(timeout: 5))
        // Read the ruler at the same screen position to verify the detail canvas follows the viewport.
        let clock = app.staticTexts["playheadTime"]
        first.click()
        let initialTime = try seconds(from: XCTUnwrap(clock.value as? String))
        waveform.scroll(byDeltaX: -100, deltaY: 0)
        first.click()
        let scrolledTime = try seconds(from: XCTUnwrap(clock.value as? String))
        XCTAssertGreaterThan(scrolledTime, initialTime)
        let left = navigator.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5))
        let right = navigator.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5))
        left.press(forDuration: 0.1, thenDragTo: right)
        first.click()
        let draggedTime = try seconds(from: XCTUnwrap(clock.value as? String))
        XCTAssertGreaterThan(draggedTime, scrolledTime)
        let screenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        screenshot.name = "定位、分段校对与重新打开"; screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    private func seconds(from clock: String) throws -> Double {
        let colon = try XCTUnwrap(clock.firstIndex(of: ":"))
        let minutes = try XCTUnwrap(Int(clock[..<colon]))
        let seconds = try XCTUnwrap(Double(clock[clock.index(after: colon)...]))
        return Double(minutes * 60) + seconds
    }

    @MainActor private func openStudy(in app: XCUIApplication) {
        app.buttons["openStudy"].click()
        let skip = app.buttons["跳过引导"]
        XCTAssertTrue(skip.waitForExistence(timeout: 5))
        skip.click()
    }

    @MainActor private func chooseCategory(_ category: String, in app: XCUIApplication) {
        let list = app.scrollViews.containing(.outline, identifier: "catalogNavigation").firstMatch
        let button = app.buttons["catalogCategory-" + category]
        if !button.exists {
            let group: String
            switch category {
            case "emotion", "event", "loudness": group = "sound"
            case "chord", "rhythm", "repetition", "melody": group = "music"
            case "insight", "models": group = "interpretation"
            default: group = "structure"
            }
            let toggle = app.buttons["catalogGroup-" + group]
            reveal(toggle, in: list)
            toggle.click()
        }
        reveal(button, in: list)
        button.click()
    }

    @MainActor private func reveal(_ element: XCUIElement, in scrollView: XCUIElement) {
        // A compact sidebar can be shorter than a 280-point scroll. Overlap successive
        // viewports so a middle row cannot jump from below the list to above it.
        let viewport = scrollView.frame
        let step = viewport.height / 2
        let first = element.frame.midY < viewport.midY ? step : -step
        for delta in [first, -first] {
            for _ in 0..<8 {
                if element.isHittable { break }
                scrollView.scroll(byDeltaX: 0, deltaY: delta)
            }
        }
        XCTAssertTrue(element.isHittable, element.debugDescription)
    }

}
