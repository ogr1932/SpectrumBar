import AppKit
import Combine
import SwiftUI

@main
struct SpectrumBarApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
  var body: some Scene {
    Window("SpectrumBar", id: "main") {
      ContentView(model: delegate.model)
        .background {
          TouchBarWindowInstaller(controller: delegate.windowTouchBarController)
            .frame(width: 0, height: 0)
        }
    }
    .defaultSize(width: 600, height: 420)
    .windowResizability(.contentSize)
  }
}

private struct TouchBarWindowInstaller: NSViewRepresentable {
  let controller: TouchBarWindowController

  func makeNSView(context: Context) -> NSView {
    let view = NSView(frame: .zero)
    DispatchQueue.main.async { [weak view] in
      if let window = view?.window { controller.attach(to: window) }
    }
    return view
  }

  func updateNSView(_ view: NSView, context: Context) {
    guard let window = view.window else { return }
    controller.attach(to: window)
  }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
  let model = SpectrumModel()
  lazy var windowTouchBarController = TouchBarWindowController(model: model)
  private var persistentTouchBar: PersistentTouchBarController?

  func applicationDidFinishLaunching(_ notification: Notification) {
    let persistent = PersistentTouchBarController(model: model)
    persistentTouchBar = persistent
    persistent.start()
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
  func applicationWillTerminate(_ notification: Notification) {
    persistentTouchBar?.stop()
    model.stop()
  }
}

final class TouchBarWindowController: NSObject, NSTouchBarDelegate {
  private let model: SpectrumModel
  private var toggleObservation: AnyCancellable?
  private weak var window: NSWindow?

  init(model: SpectrumModel) {
    self.model = model
    super.init()
    toggleObservation = model.$touchBarEnabled.dropFirst().receive(on: RunLoop.main).sink {
      [weak self] enabled in
      guard let self, let window = self.window else { return }
      window.touchBar = enabled ? self.makeTouchBar() : nil
    }
  }

  func attach(to window: NSWindow) {
    guard self.window !== window else { return }
    self.window = window
    window.touchBar = model.touchBarEnabled ? makeTouchBar() : nil
  }

  private func makeTouchBar() -> NSTouchBar? {
    guard model.touchBarEnabled else { return nil }
    let bar = NSTouchBar()
    bar.delegate = self
    bar.defaultItemIdentifiers = [.spectrum]
    return bar
  }
}

extension NSTouchBarItem.Identifier {
  static let spectrum = NSTouchBarItem.Identifier("com.example.SpectrumBar.spectrum")
}

extension TouchBarWindowController {
  func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier identifier: NSTouchBarItem.Identifier)
    -> NSTouchBarItem?
  {
    guard identifier == .spectrum else { return nil }
    let item = NSCustomTouchBarItem(identifier: identifier)
    item.view = SpectrumBarsView(model: model, touchBar: true)
    item.view.widthAnchor.constraint(equalToConstant: 600).isActive = true
    return item
  }
}

/// Uses private system-modal selectors to keep the spectrum visible across apps.
final class PersistentTouchBarController: NSObject, NSTouchBarDelegate {
  private static let trayIdentifier = NSTouchBarItem.Identifier(
    "com.example.SpectrumBar.systemTray")
  private static let contentIdentifier = NSTouchBarItem.Identifier(
    "com.example.SpectrumBar.systemModalSpectrum")
  private let model: SpectrumModel
  private var modalBar: NSTouchBar?
  private var trayItem: NSCustomTouchBarItem?
  private var observation: AnyCancellable?
  private var workspaceObserver: NSObjectProtocol?
  private var appResignObserver: NSObjectProtocol?
  private var reassertionWorkItem: DispatchWorkItem?
  private var dfrHandle: UnsafeMutableRawPointer?
  private var installed = false

  init(model: SpectrumModel) {
    self.model = model
    super.init()
  }

  func start() {
    guard !installed else { return }
    dfrHandle = dlopen(
      "/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_NOW)
    guard let dfrHandle,
      let setPresenceSymbol = dlsym(dfrHandle, "DFRElementSetControlStripPresenceForIdentifier"),
      let closeBoxSymbol = dlsym(dfrHandle, "DFRSystemModalShowsCloseBoxWhenFrontMost")
    else {
      NSLog("SpectrumBar: private Touch Bar API is unavailable on this macOS version")
      return
    }
    let addSelector = NSSelectorFromString("addSystemTrayItem:")
    guard NSTouchBarItem.responds(to: addSelector) else {
      NSLog("SpectrumBar: NSTouchBarItem system tray selector is unavailable")
      dlclose(dfrHandle)
      self.dfrHandle = nil
      return
    }
    typealias PresenceFunction = @convention(c) (CFString, ObjCBool) -> Void
    typealias CloseBoxFunction = @convention(c) (ObjCBool) -> Void
    unsafeBitCast(setPresenceSymbol, to: PresenceFunction.self)(
      Self.trayIdentifier.rawValue as CFString, ObjCBool(true))
    unsafeBitCast(closeBoxSymbol, to: CloseBoxFunction.self)(ObjCBool(true))

    let button = NSButton(
      image: NSImage(systemSymbolName: "waveform", accessibilityDescription: "SpectrumBar")!,
      target: self, action: #selector(showModal))
    button.toolTip = "SpectrumBar spectrum"
    let item = NSCustomTouchBarItem(identifier: Self.trayIdentifier)
    item.view = button
    trayItem = item
    NSTouchBarItem.perform(addSelector, with: item)

    let bar = NSTouchBar()
    bar.delegate = self
    bar.defaultItemIdentifiers = [Self.contentIdentifier]
    modalBar = bar
    installed = true
    observeApplicationChanges()
    observation = model.$touchBarEnabled.removeDuplicates().receive(on: RunLoop.main).sink {
      [weak self] enabled in
      if enabled {
        self?.showModal()
      } else {
        self?.cancelModalRestore()
        self?.hideModal()
      }
    }
  }

  func stop() {
    observation?.cancel()
    observation = nil
    cancelModalRestore()
    if let workspaceObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
      self.workspaceObserver = nil
    }
    if let appResignObserver {
      NotificationCenter.default.removeObserver(appResignObserver)
      self.appResignObserver = nil
    }
    hideModal()
    let removeSelector = NSSelectorFromString("removeSystemTrayItem:")
    if let trayItem, NSTouchBarItem.responds(to: removeSelector) {
      NSTouchBarItem.perform(removeSelector, with: trayItem)
    }
    if let dfrHandle,
      let symbol = dlsym(dfrHandle, "DFRElementSetControlStripPresenceForIdentifier")
    {
      typealias PresenceFunction = @convention(c) (CFString, ObjCBool) -> Void
      unsafeBitCast(symbol, to: PresenceFunction.self)(
        Self.trayIdentifier.rawValue as CFString, ObjCBool(false))
      dlclose(dfrHandle)
      self.dfrHandle = nil
    }
    installed = false
  }

  private func observeApplicationChanges() {
    workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification,
      object: NSWorkspace.shared,
      queue: .main
    ) { [weak self] _ in
      self?.scheduleModalRestore()
    }
    appResignObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didResignActiveNotification,
      object: NSApp,
      queue: .main
    ) { [weak self] _ in
      self?.scheduleModalRestore()
    }
  }

  private func scheduleModalRestore() {
    guard installed, model.touchBarEnabled else { return }
    cancelModalRestore()
    let workItem = DispatchWorkItem { [weak self] in
      guard let self, self.installed, self.model.touchBarEnabled else { return }
      self.showModal()
    }
    reassertionWorkItem = workItem
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: workItem)
  }

  private func cancelModalRestore() {
    reassertionWorkItem?.cancel()
    reassertionWorkItem = nil
  }

  @objc private func showModal() {
    guard installed, let modalBar else { return }
    let placementSelector = NSSelectorFromString(
      "presentSystemModalTouchBar:placement:systemTrayItemIdentifier:")
    if let method = class_getClassMethod(NSTouchBar.self, placementSelector) {
      typealias PresentWithPlacement = @convention(c) (
        AnyClass, Selector, NSTouchBar, Int64, NSString
      ) -> Void
      unsafeBitCast(method_getImplementation(method), to: PresentWithPlacement.self)(
        NSTouchBar.self, placementSelector, modalBar, 0, Self.trayIdentifier.rawValue as NSString)
      return
    }
    let selector = NSSelectorFromString("presentSystemModalTouchBar:systemTrayItemIdentifier:")
    if NSTouchBar.responds(to: selector) {
      NSTouchBar.perform(selector, with: modalBar, with: Self.trayIdentifier.rawValue as NSString)
    } else {
      let legacySelector = NSSelectorFromString(
        "presentSystemModalFunctionBar:systemTrayItemIdentifier:")
      if NSTouchBar.responds(to: legacySelector) {
        NSTouchBar.perform(
          legacySelector, with: modalBar, with: Self.trayIdentifier.rawValue as NSString)
      } else {
        NSLog("SpectrumBar: system-modal Touch Bar selectors are unavailable")
      }
    }
  }

  private func hideModal() {
    guard let modalBar else { return }
    for name in ["dismissSystemModalTouchBar:", "dismissSystemModalFunctionBar:"] {
      let selector = NSSelectorFromString(name)
      if NSTouchBar.responds(to: selector) {
        NSTouchBar.perform(selector, with: modalBar)
        return
      }
    }
  }

  func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier identifier: NSTouchBarItem.Identifier)
    -> NSTouchBarItem?
  {
    guard identifier == Self.contentIdentifier else { return nil }
    let item = NSCustomTouchBarItem(identifier: identifier)
    item.view = SpectrumBarsView(model: model, touchBar: true)
    item.view.widthAnchor.constraint(equalToConstant: 620).isActive = true
    return item
  }
}
