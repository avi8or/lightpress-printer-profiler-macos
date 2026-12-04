import AppKit

func verifyArgyllLookup(in root:URL)throws {
    let fm=FileManager.default
    let applications=root.resolvingSymlinksInPath().standardizedFileURL.appendingPathComponent("Install locations")
    let unpacked=applications.appendingPathComponent("Argyll_V3.10")
    let bin=unpacked.appendingPathComponent("bin"),partial=applications.appendingPathComponent("Argyll_V3.9/bin")
    let unrelated=applications.appendingPathComponent("Other/bin")
    for folder in [bin,partial,unrelated]{try fm.createDirectory(at:folder,withIntermediateDirectories:true)}
    func executable(_ name:String,in folder:URL)throws {
        let url=folder.appendingPathComponent(name)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to:url);try fm.setAttributes([.posixPermissions:0o755],ofItemAtPath:url.path)
    }
    for tool in ArgyllInstallation.tools{try executable(tool,in:bin)}
    try executable("colprof",in:partial);try executable("average",in:unrelated)
    let discovered=ArgyllInstallation.releaseFolders(in:applications)
    let versions=discovered.map{$0.deletingLastPathComponent().lastPathComponent}
    guard versions==["Argyll_V3.10","Argyll_V3.9"] else{throw WorkError("Unexpected ArgyllCMS release order: "+versions.joined(separator:", "))}
    guard ArgyllInstallation.find(in:[unrelated]).directory==nil else{throw WorkError("An unrelated average executable was identified as ArgyllCMS.")}
    let foreign=unrelated.appendingPathComponent("colprof")
    try Data([0x7f,0x45,0x4c,0x46]).write(to:foreign);try fm.setAttributes([.posixPermissions:0o755],ofItemAtPath:foreign.path)
    guard !ArgyllInstallation.selected(unrelated).recognized else{throw WorkError("An executable from an unsupported platform was identified as usable.")}
    guard ArgyllInstallation.find(in:[partial,bin]).directory==bin else{throw WorkError("An incomplete installation hid a complete one.")}
    let previous=appPreferences.string(forKey:ArgyllInstallation.preference)
    defer{appPreferences.set(previous,forKey:ArgyllInstallation.preference)}
    try ArgyllInstallation.useFolder(unpacked)
    guard try argyllTool("printtarg").path==bin.appendingPathComponent("printtarg").path,
          ArgyllInstallation.current().complete else{throw WorkError("A selected release folder did not reach the runtime tools.")}
    let refused=(try? ArgyllInstallation.useFolder(unrelated)) == nil
    guard refused,ArgyllInstallation.current().directory?.path==bin.path else{throw WorkError("An invalid selection replaced the working installation.")}
    try ArgyllInstallation.useFolder(partial)
    guard ArgyllInstallation.current().missing.contains("chartread"),(try? argyllTool("chartread"))==nil else{throw WorkError("The app mixed tools from different installations.")}
    try fm.moveItem(at:partial,to:applications.appendingPathComponent("Moved bin"))
    let local=ArgyllInstallation.current {ArgyllInstallation.find(in:discovered)}
    let expected=bin.appendingPathComponent("colprof").resolvingSymlinksInPath()
    guard local.complete,try local.executable("colprof").resolvingSymlinksInPath()==expected else{
        throw WorkError("A folder saved on another Mac blocked its local installation.")
    }
    let absent=ArgyllInstallation.current {ArgyllInstallation.find(in:[unrelated])}
    guard !absent.recognized,absent.directory==nil,(try? absent.executable("colprof"))==nil else{
        throw WorkError("The missing saved folder was used after automatic discovery found no tools.")
    }
    print("Verified local discovery after a saved folder disappears, manual selection, partial installs and missing tools.")
}

func verifyWindowSizing(workspace: NSWindow, library: URL, showRevisions: ([ProjectRevision]) -> Void) throws {
    let roomy = NSRect(x: -1920, y: 80, width: 1920, height: 1040)
    let requested = NSSize(width: 1000, height: 712)
    let normal = AppWindowSizing.frame(for: requested, within: roomy)
    guard roomy.contains(normal), normal.size == requested else {
        throw WorkError("A window that fits the external display lost its requested size or position: \(normal).")
    }
    let laptop = NSRect(x: 1800, y: -96, width: 1024, height: 686)
    let compact = AppWindowSizing.frame(for: NSSize(width: 1440, height: 920), within: laptop)
    guard laptop.contains(compact), compact.width >= 780, compact.height >= 590 else {
        throw WorkError("The compact opening frame \(compact) does not fit the available display \(laptop).")
    }

    func checkToggles(_ window: NSWindow, sidebar: Bool = false, startsOpen: Bool = false) throws {
        guard let split = window.contentViewController as? NSSplitViewController,
              let pane = split.splitViewItems.first(where: { sidebar ? $0.behavior == .sidebar : $0.viewController is ContextInspector }),
              let center = split.splitViewItems.first(where: { $0.behavior == .default })?.viewController.view,
              let button = window.toolbar?.items.first(where: {
                  sidebar ? $0.action == #selector(NSSplitViewController.toggleSidebar(_:)) : $0.itemIdentifier == ContextInspector.toolbarID
              }), let action = button.action else { throw WorkError("The window is missing its pane or toolbar action.") }
        window.layoutIfNeeded()
        let original = window.frame
        let centerWidth = center.bounds.width
        let wasCollapsed = pane.isCollapsed
        guard sidebar ? !wasCollapsed : wasCollapsed != startsOpen else { throw WorkError("Unexpected initial visibility of '\(button.label)'.") }
        let initialPaneWidth = pane.viewController.view.bounds.width
        for opening in [wasCollapsed, !wasCollapsed, wasCollapsed, !wasCollapsed] {
            var dispatched = false
            var finishedAnimation = false
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                dispatched = NSApp.sendAction(action, to: button.target, from: button)
            } completionHandler: { finishedAnimation = true }
            window.layoutIfNeeded()
            if sidebar {
                // AppKit's sidebar toolbar action posts its own animation even in a zero-duration transaction.
                let target = opening ? centerWidth : centerWidth+initialPaneWidth
                let deadline = Date().addingTimeInterval(2)
                while (!finishedAnimation || pane.isCollapsed == opening || abs(center.bounds.width-target) > 1
                       || pane.viewController.view.isHiddenOrHasHiddenAncestor == opening), Date() < deadline {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.01))
                    window.layoutIfNeeded()
                }
                guard finishedAnimation, abs(center.bounds.width-target) <= 1 else {
                    throw WorkError("The sidebar did not finish resizing the center to \(target) points.")
                }
            }
            let width = center.bounds.width
            guard dispatched, pane.isCollapsed != opening, window.frame == original else {
                throw WorkError("\(window.title) toolbar '\(button.label)' \(opening ? "show" : "hide") changed \(original) to \(window.frame) or did not toggle.")
            }
            if opening {
                guard pane.viewController.view.bounds.width >= pane.minimumThickness, width > 0 else {
                    throw WorkError("The visible pane did not share the window with its content.")
                }
            }
            if pane.isCollapsed == wasCollapsed, abs(width-centerWidth) > 1 {
                throw WorkError("\(window.title) toolbar '\(button.label)' returned the center to \(width) points, expected \(centerWidth) in a \(original.width)-point window.")
            }
            if wasCollapsed, opening, width >= centerWidth {
                throw WorkError("Opening the pane did not resize the center.")
            }
        }
    }

    func atMinimumWidth(_ window: NSWindow, check: () throws -> Void) throws {
        let original = window.frame
        defer { window.setFrame(original, display: true) }
        var compact = original
        compact.size.width = window.minSize.width
        window.setFrame(compact, display: true)
        window.layoutIfNeeded()
        guard abs(window.frame.width - compact.width) <= 1 else { throw WorkError("The window could not reach its advertised minimum width: \(window.frame.width) instead of \(compact.width).") }
        try check()
    }

    let revisions = ["First RGB printer candidate with a long recording medium and quality setting.icc",
                     "Second RGB printer candidate using a different paper-specific mapping reference.icc"]
        .map { ProjectRevision(id: UUID(), name: $0, added: .distantPast) }
    try atMinimumWidth(workspace) {
        let compactFrame = workspace.frame
        showRevisions(revisions)
        workspace.layoutIfNeeded()
        guard workspace.frame == compactFrame else { throw WorkError("Opening the populated stage changed the compact window frame.") }
        // The stage shown is the Profiles page, whose settings are in the inspector, so it starts open.
        try checkToggles(workspace, startsOpen: true)
        try checkToggles(workspace, sidebar: true)
    }
    try checkToggles(workspace, startsOpen: true)
    try checkToggles(workspace, sidebar: true)
    showRevisions([])
    try atMinimumWidth(workspace) { try checkToggles(workspace, startsOpen: true) }

    let fixtures = library.appendingPathComponent("Window-sizing-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: fixtures, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: fixtures) }
    let profiles = try [CGColorSpace.sRGB, CGColorSpace.adobeRGB1998].enumerated().map { index, name in
        guard let bytes = CGColorSpace(name: name)?.copyICCData() else { throw WorkError("The temporary RGB fixture is unavailable.") }
        let url = fixtures.appendingPathComponent("RGB \(index+1).icc")
        try (bytes as Data).write(to: url)
        return url
    }
    // Two profiles together belong to the Profiles page, so a window of its own holds one file's inspection.
    let owner = try WorkInspector(work: OpenWork.open([profiles[0]]), library: library, projects: { [] }, didKeep: { _, _, _ in })
    owner.start()
    defer { owner.window.close() }
    owner.window.layoutIfNeeded()
    guard let screen = owner.window.screen?.visibleFrame, screen.insetBy(dx: -1, dy: -1).contains(owner.window.frame) else {
        throw WorkError("The standalone inspector opened outside the visible display.")
    }
    if screen.width >= requested.width, owner.window.frame.width <= owner.window.minSize.width {
        throw WorkError("The standalone inspector opened at its minimum width on a display with room for its preferred size.")
    }
    try checkToggles(owner.window)
    try atMinimumWidth(owner.window) { try checkToggles(owner.window) }
    owner.go("Details")
    try verifyWindowForms(owner)
    print("Verified opening frames on compact and external displays and repeated inspector toolbar toggles at default and minimum widths.")
}
