// AccelToggle — 메뉴 막대에서 브라우저 하드웨어 가속을 켜고 끄는 앱
// 왼쪽 클릭: 선택한 브라우저 가속 토글 / 오른쪽 클릭: 메뉴
// 동작: 브라우저 정상 종료 → "Local State"의 hardware_acceleration_mode.enabled 변경 → 재실행
// 크로미움 계열 브라우저(Chrome, Edge, Brave, Vivaldi 등)는 같은 설정 키를 사용하므로 공통으로 동작합니다

import AppKit
import ServiceManagement

// MARK: - 지원 브라우저 목록 (여기에 추가하면 메뉴에 표시됩니다)

struct Browser {
    let name: String
    let bundleID: String
    /// ~/Library/Application Support/ 아래 사용자 데이터 폴더
    let dataDir: String

    var localStateURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support")
            .appendingPathComponent(dataDir)
            .appendingPathComponent("Local State")
    }

    var isInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil
    }
}

let allBrowsers: [Browser] = [
    Browser(name: "Google Chrome",      bundleID: "com.google.Chrome",        dataDir: "Google/Chrome"),
    Browser(name: "Google Chrome Beta", bundleID: "com.google.Chrome.beta",   dataDir: "Google/Chrome Beta"),
    Browser(name: "Microsoft Edge",     bundleID: "com.microsoft.edgemac",    dataDir: "Microsoft Edge"),
    Browser(name: "Brave",              bundleID: "com.brave.Browser",        dataDir: "BraveSoftware/Brave-Browser"),
    Browser(name: "Vivaldi",            bundleID: "com.vivaldi.Vivaldi",      dataDir: "Vivaldi"),
]

/// DRM 시청 모드를 제안할 OTT 사이트 기본 목록 (메뉴에서 추가·삭제할 수 있습니다)
let defaultOTTDomains = [
    "netflix.com", "laftel.net", "tving.com", "wavve.com", "coupangplay.com",
    "disneyplus.com", "watcha.com", "primevideo.com", "tv.apple.com",
]

// MARK: - 앱

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var busy = false
    /// 재시작 중에 들어온 요청 (재시작이 끝난 뒤 적용합니다)
    private var pendingAcceleration: Bool?
    /// 재시작이 끝난 직후 잠시 클릭을 무시하는 시각 (연속 클릭 방지)
    private var clickCooldownUntil = Date.distantPast
    private var lastSidecar = false
    private var screenWorkItem: DispatchWorkItem?

    // OTT 사이트 감지 상태 (Sidecar 연결이 해제되면 초기화됩니다)
    private var ottTimer: Timer?
    private var ottPrompting = false
    private var ottSuppressed = false   // 이번 연결 동안 묻지 않음
    private var ottTurnedOff = false    // OTT 감지로 가속을 껐는지 여부
    private var automationDenied = false

    private var installedBrowsers: [Browser] { allBrowsers.filter { $0.isInstalled } }

    /// 현재 대상 브라우저 (메뉴에서 선택하며, 선택값은 저장됩니다)
    private var target: Browser? {
        let saved = UserDefaults.standard.string(forKey: "targetBundleID")
        let installed = installedBrowsers
        return installed.first { $0.bundleID == saved } ?? installed.first
    }

    private var autoSidecar: Bool {
        get { UserDefaults.standard.bool(forKey: "autoSidecar") }
        set { UserDefaults.standard.set(newValue, forKey: "autoSidecar") }
    }

    private var autoOTT: Bool {
        get { UserDefaults.standard.bool(forKey: "autoOTT") }
        set { UserDefaults.standard.set(newValue, forKey: "autoOTT") }
    }

    private var ottDomains: [String] {
        get { UserDefaults.standard.stringArray(forKey: "ottDomains") ?? defaultOTTDomains }
        set { UserDefaults.standard.set(newValue, forKey: "ottDomains") }
    }

    // MARK: 시작

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        lastSidecar = sidecarConnected()

        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(appChanged(_:)),
                       name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        ws.addObserver(self, selector: #selector(appChanged(_:)),
                       name: NSWorkspace.didTerminateApplicationNotification, object: nil)

        // Sidecar가 연결된 동안 3초마다 OTT 사이트 접속 여부를 확인합니다
        ottTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.checkOTT()
        }

        refreshIcon()
    }

    // MARK: 설정 파일 읽기/쓰기

    private func readAcceleration(_ b: Browser) -> Bool {
        guard let data = try? Data(contentsOf: b.localStateURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let mode = root["hardware_acceleration_mode"] as? [String: Any],
              let enabled = mode["enabled"] as? Bool
        else { return true } // 값이 없으면 기본값(켜짐)으로 간주합니다
        return enabled
    }

    private func writeAcceleration(_ b: Browser, _ enabled: Bool) -> Bool {
        let fm = FileManager.default
        guard let data = try? Data(contentsOf: b.localStateURL),
              var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            showAlert("\(b.name) 설정 파일(Local State)을 읽을 수 없습니다.\n전체 디스크 접근 권한을 확인하거나, 브라우저를 한 번 실행했다가 종료한 뒤 다시 시도하십시오.")
            return false
        }

        // 처음 한 번만 원본을 백업합니다
        let backup = b.localStateURL.deletingLastPathComponent()
            .appendingPathComponent("Local State.acceltoggle-backup")
        if !fm.fileExists(atPath: backup.path) {
            try? fm.copyItem(at: b.localStateURL, to: backup)
        }

        var mode = root["hardware_acceleration_mode"] as? [String: Any] ?? [:]
        mode["enabled"] = enabled
        root["hardware_acceleration_mode"] = mode

        do {
            let out = try JSONSerialization.data(withJSONObject: root)
            try out.write(to: b.localStateURL, options: .atomic)
            return true
        } catch {
            showAlert("설정 파일을 저장하지 못했습니다: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: 브라우저 제어

    private func running(_ b: Browser) -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: b.bundleID)
    }

    private func setAcceleration(_ b: Browser, _ enabled: Bool) {
        // 재시작 중에는 새로 재시작하지 않고, 마지막 요청만 기억했다가 끝난 뒤 적용합니다
        // (브라우저가 켜지는 도중에 다시 종료되면 창이 복원되지 않을 수 있습니다)
        guard !busy else { pendingAcceleration = enabled; return }
        let apps = running(b)

        // 브라우저가 꺼져 있으면 파일만 변경합니다 (다음 실행부터 적용)
        if apps.isEmpty {
            _ = writeAcceleration(b, enabled)
            refreshIcon()
            return
        }

        busy = true
        refreshIcon()
        apps.forEach { $0.terminate() } // Cmd+Q와 같은 정상 종료입니다

        waitForExit(b, deadline: Date().addingTimeInterval(15)) { [weak self] exited in
            guard let self = self else { return }
            guard exited else {
                self.busy = false
                self.pendingAcceleration = nil
                self.refreshIcon()
                self.showAlert("\(b.name)이(가) 종료되지 않았습니다. 종료 확인 창이 표시되어 있는지 확인하십시오.")
                return
            }
            // 브라우저가 종료하면서 Local State를 기록하므로, 완전히 종료된 뒤 잠시 기다렸다가 수정합니다
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                guard self.writeAcceleration(b, enabled) else {
                    self.finishRestart(b)
                    return
                }
                self.launch(b)
                // 창이 다시 표시될 때까지 재시작 중 상태를 유지합니다
                self.waitForWindow(b, deadline: Date().addingTimeInterval(15)) { found in
                    if !found { self.recoverWindow(b) }
                    self.finishRestart(b)
                }
            }
        }
    }

    private func waitForExit(_ b: Browser, deadline: Date, completion: @escaping (Bool) -> Void) {
        if running(b).isEmpty { completion(true); return }
        if Date() > deadline { completion(false); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            self.waitForExit(b, deadline: deadline, completion: completion)
        }
    }

    private func finishRestart(_ b: Browser) {
        busy = false
        clickCooldownUntil = Date().addingTimeInterval(3)
        refreshIcon()
        if let pending = pendingAcceleration {
            pendingAcceleration = nil
            if pending != readAcceleration(b) { setAcceleration(b, pending) }
        }
    }

    /// 브라우저에 일반 창(높이 100pt 이상, 메뉴 막대 등 제외)이 하나라도 있는지 확인합니다
    /// 창 위치·크기는 화면 기록 권한 없이 읽을 수 있습니다
    private func hasWindow(_ b: Browser) -> Bool {
        let pids = Set(running(b).map { $0.processIdentifier })
        guard !pids.isEmpty,
              let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]]
        else { return false }
        return list.contains { w in
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let dict = w[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict as CFDictionary)
            else { return false }
            return rect.height > 100
        }
    }

    private func waitForWindow(_ b: Browser, deadline: Date, completion: @escaping (Bool) -> Void) {
        if hasWindow(b) { completion(true); return }
        if Date() > deadline { completion(false); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            self.waitForWindow(b, deadline: deadline, completion: completion)
        }
    }

    /// 재시작 후 창이 복원되지 않은 경우: 새 창을 요청하고 복원 방법을 안내합니다
    private func recoverWindow(_ b: Browser) {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: b.bundleID) {
            // 이미 실행 중인 앱을 다시 열면 macOS가 새 창을 요청합니다 (Dock 아이콘 클릭과 같습니다)
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
        showAlert("\(b.name)을(를) 재시작했지만 창이 복원되지 않았습니다.\n창이 계속 보이지 않으면 Dock에서 \(b.name)을(를) 종료한 뒤 다시 실행하고, 방문 기록 → 최근에 닫은 탭에서 탭을 복원하십시오.")
    }

    private func launch(_ b: Browser) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: b.bundleID) else {
            showAlert("\(b.name)을(를) 찾을 수 없습니다.")
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        // 종료 직전에 열려 있던 탭과 창을 복원합니다 (크롬의 "시작 시" 설정과 관계없이 적용됩니다)
        config.arguments = ["--restore-last-session"]
        NSWorkspace.shared.openApplication(at: url, configuration: config)
    }

    // MARK: Sidecar 감지

    private func sidecarConnected() -> Bool {
        NSScreen.screens.contains { screen in
            let name = screen.localizedName.lowercased()
            return name.contains("sidecar") || name.contains("ipad")
        }
    }

    @objc private func screensChanged() {
        // 화면 변경 이벤트가 여러 번 발생하므로 1.5초 동안 모아서 한 번에 처리합니다
        screenWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let now = self.sidecarConnected()
            guard now != self.lastSidecar else { return }
            self.lastSidecar = now
            if self.autoSidecar, let b = self.target {
                self.setAcceleration(b, !now) // Sidecar가 연결되면 가속을 끕니다
            } else if !now, self.ottTurnedOff, let b = self.target {
                self.setAcceleration(b, true) // OTT 감지로 껐던 가속을 다시 켭니다
            }
            if !now {
                self.ottSuppressed = false
                self.ottTurnedOff = false
            }
        }
        screenWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
    }

    @objc private func appChanged(_ note: Notification) {
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if app?.bundleIdentifier == target?.bundleID { refreshIcon() }
    }

    // MARK: OTT 사이트 감지

    /// 실행 중인 브라우저에서 각 창의 현재 탭 주소를 가져옵니다 (자동화 권한이 필요합니다)
    private func activeTabURLs(_ b: Browser) -> [String]? {
        let source = "tell application id \"\(b.bundleID)\" to get URL of active tab of every window"
        guard let script = NSAppleScript(source: source) else { return nil }
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        if let error = error {
            // -1743: 사용자가 자동화 권한을 거부함
            if (error[NSAppleScript.errorNumber] as? Int) == -1743 {
                automationDenied = true
                showAlert("\(b.name)의 탭 주소를 확인할 권한이 없습니다.\n시스템 설정 → 개인정보 보호 및 보안 → 자동화에서 AccelToggle의 \(b.name) 항목을 켠 뒤, 메뉴에서 OTT 사이트 감지를 다시 켜십시오.")
            }
            return nil
        }
        if result.numberOfItems == 0 { return result.stringValue.map { [$0] } ?? [] }
        return (1...result.numberOfItems).compactMap { result.atIndex($0)?.stringValue }
    }

    /// 주소가 OTT 목록에 있으면 해당 도메인을 반환합니다 (하위 도메인 포함)
    private func matchedOTT(_ urlString: String) -> String? {
        guard let host = URL(string: urlString)?.host?.lowercased() else { return nil }
        return ottDomains.first { host == $0 || host.hasSuffix("." + $0) }
    }

    private func checkOTT() {
        guard autoOTT, !automationDenied, !busy, !ottPrompting, !ottSuppressed,
              sidecarConnected(), let b = target,
              !running(b).isEmpty,      // 꺼진 브라우저를 실행시키지 않도록 확인합니다
              readAcceleration(b)       // 이미 꺼져 있으면 할 일이 없습니다
        else { return }

        guard let domain = activeTabURLs(b)?.lazy.compactMap({ self.matchedOTT($0) }).first else { return }

        ottPrompting = true
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Sidecar에서 \(domain)에 접속했습니다"
        alert.informativeText = "하드웨어 가속이 켜져 있으면 화면이 검게 표시될 수 있습니다.\n\(b.name)을(를) DRM 시청 모드(가속 꺼짐)로 재시작하시겠습니까? 열려 있던 탭은 복원됩니다.\n\nSidecar 연결을 해제하면 가속이 다시 켜집니다."
        alert.addButton(withTitle: "재시작")
        alert.addButton(withTitle: "이번 연결 동안 묻지 않기")
        let response = alert.runModal()
        ottPrompting = false

        if response == .alertFirstButtonReturn {
            ottTurnedOff = true
            setAcceleration(b, false)
        } else {
            ottSuppressed = true
        }
    }

    // MARK: 메뉴 막대 UI

    private func refreshIcon() {
        guard let button = statusItem.button else { return }
        let symbol: String
        let tip: String
        if let b = target {
            if busy {
                symbol = "arrow.triangle.2.circlepath"; tip = "\(b.name) 재시작 중…"
            } else if readAcceleration(b) {
                symbol = "bolt.fill"; tip = "\(b.name) 하드웨어 가속 켜짐 (클릭하면 끕니다)"
            } else {
                symbol = "film"; tip = "\(b.name) 하드웨어 가속 꺼짐 / DRM 시청 모드 (클릭하면 켭니다)"
            }
        } else {
            symbol = "questionmark.circle"; tip = "지원하는 브라우저가 설치되어 있지 않습니다"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        image?.isTemplate = true
        button.image = image
        button.toolTip = tip
    }

    @objc private func statusClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showMenu()
        } else if let b = target {
            manualToggle(b)
        } else {
            showMenu()
        }
    }

    private func showMenu() {
        statusItem.menu = buildMenu()
        statusItem.button?.performClick(nil)
        statusItem.menu = nil // 왼쪽 클릭이 다시 토글로 동작하도록 메뉴를 해제합니다
    }

    /// 앱이 실행 중일 때 Spotlight·Finder에서 다시 열면 마우스 위치에 메뉴를 띄웁니다
    /// (메뉴 막대 아이콘이 많아 노치 뒤로 가려진 경우에도 앱을 조작할 수 있습니다)
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        buildMenu().popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        return false
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()

        if let b = target {
            let enabled = readAcceleration(b)
            let on = !running(b).isEmpty
            let header = NSMenuItem(
                title: "\(b.name) · 가속 \(enabled ? "켜짐" : "꺼짐") · \(on ? "실행 중" : "꺼짐")",
                action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())

            let toggle = NSMenuItem(
                title: enabled ? "가속 끄기 (DRM 시청 모드)" : "가속 켜기 (일반 모드)",
                action: #selector(toggleFromMenu), keyEquivalent: "")
            toggle.target = self
            if busy { toggle.action = nil; toggle.title = "재시작 중…" } // 재시작 중에는 비활성화합니다
            menu.addItem(toggle)
            menu.addItem(.separator())
        }

        // 대상 브라우저 선택
        let browserMenu = NSMenu()
        for b in installedBrowsers {
            let item = NSMenuItem(title: b.name, action: #selector(selectBrowser(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = b.bundleID
            item.state = (b.bundleID == target?.bundleID) ? .on : .off
            browserMenu.addItem(item)
        }
        if installedBrowsers.isEmpty {
            let none = NSMenuItem(title: "설치된 크로미움 브라우저 없음", action: nil, keyEquivalent: "")
            none.isEnabled = false
            browserMenu.addItem(none)
        }
        let browserItem = NSMenuItem(title: "대상 브라우저", action: nil, keyEquivalent: "")
        browserItem.submenu = browserMenu
        menu.addItem(browserItem)
        menu.addItem(.separator())

        let auto = NSMenuItem(title: "Sidecar 연결 시 자동 전환",
                              action: #selector(toggleAutoSidecar), keyEquivalent: "")
        auto.target = self
        auto.state = autoSidecar ? .on : .off
        menu.addItem(auto)

        let ott = NSMenuItem(title: "Sidecar에서 OTT 사이트 접속 시 알림",
                             action: #selector(toggleAutoOTT), keyEquivalent: "")
        ott.target = self
        ott.state = autoOTT ? .on : .off
        menu.addItem(ott)

        // OTT 사이트 목록 (항목을 누르면 삭제합니다)
        let ottMenu = NSMenu()
        for d in ottDomains {
            let item = NSMenuItem(title: d, action: #selector(removeOTTDomain(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = d
            item.toolTip = "누르면 목록에서 삭제합니다"
            ottMenu.addItem(item)
        }
        ottMenu.addItem(.separator())
        let add = NSMenuItem(title: "사이트 추가…", action: #selector(addOTTDomain), keyEquivalent: "")
        add.target = self
        ottMenu.addItem(add)
        let reset = NSMenuItem(title: "기본 목록으로 되돌리기", action: #selector(resetOTTDomains), keyEquivalent: "")
        reset.target = self
        ottMenu.addItem(reset)
        let ottListItem = NSMenuItem(title: "OTT 사이트 목록", action: nil, keyEquivalent: "")
        ottListItem.submenu = ottMenu
        menu.addItem(ottListItem)

        let login = NSMenuItem(title: "로그인 시 자동 실행",
                               action: #selector(toggleLoginItem), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        return menu
    }

    @objc private func toggleFromMenu() {
        guard let b = target else { return }
        manualToggle(b)
    }

    /// 직접 토글한 경우: Sidecar 연결 중에 가속을 다시 켰다면 이번 연결 동안은 OTT 알림을 띄우지 않습니다
    private func manualToggle(_ b: Browser) {
        // 재시작 중이거나 막 끝난 직후의 클릭은 무시합니다 (연속 클릭으로 재시작이 겹치는 것을 막습니다)
        // 자동 전환(Sidecar·OTT) 요청은 이와 달리 기억했다가 재시작이 끝난 뒤 적용합니다
        guard !busy, Date() >= clickCooldownUntil else {
            NSSound.beep()
            return
        }
        let enable = !readAcceleration(b)
        if enable && sidecarConnected() { ottSuppressed = true }
        if enable { ottTurnedOff = false }
        setAcceleration(b, enable)
    }

    @objc private func toggleAutoOTT() {
        autoOTT.toggle()
        if autoOTT {
            autoSidecar = false
            automationDenied = false
            ottSuppressed = false
        }
    }

    @objc private func removeOTTDomain(_ sender: NSMenuItem) {
        guard let d = sender.representedObject as? String else { return }
        ottDomains.removeAll { $0 == d }
    }

    @objc private func addOTTDomain() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "OTT 사이트 추가"
        alert.informativeText = "도메인을 입력하십시오 (예: netflix.com). 하위 도메인도 함께 감지됩니다."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "example.com"
        alert.accessoryView = field
        alert.addButton(withTitle: "추가")
        alert.addButton(withTitle: "취소")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        // 주소 전체를 붙여 넣어도 도메인만 추출합니다
        var text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let host = URL(string: text)?.host { text = host }
        else if let host = URL(string: "https://" + text)?.host { text = host }
        if text.hasPrefix("www.") { text.removeFirst(4) }
        guard !text.isEmpty, text.contains(".") else {
            showAlert("올바른 도메인이 아닙니다.")
            return
        }
        if !ottDomains.contains(text) { ottDomains.append(text) }
    }

    @objc private func resetOTTDomains() {
        UserDefaults.standard.removeObject(forKey: "ottDomains")
    }

    @objc private func selectBrowser(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        UserDefaults.standard.set(id, forKey: "targetBundleID")
        refreshIcon()
    }

    // 두 자동 기능을 함께 켜면 재시작이 겹칠 수 있으므로, 하나를 켜면 다른 하나는 끕니다
    @objc private func toggleAutoSidecar() {
        autoSidecar.toggle()
        if autoSidecar { autoOTT = false }
    }

    @objc private func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            showAlert("로그인 항목을 설정하지 못했습니다: \(error.localizedDescription)\n앱을 '응용 프로그램' 폴더로 옮긴 뒤 다시 시도하십시오.")
        }
    }

    private func showAlert(_ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "AccelToggle"
        alert.informativeText = message
        alert.runModal()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory) // Dock 아이콘 없이 메뉴 막대에만 표시합니다
app.run()
