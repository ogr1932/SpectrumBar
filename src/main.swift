import AppKit
import Combine
import SwiftUI

@main
struct SpectrumBarApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
  var body: some Scene { Settings { EmptyView() } }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
  private var window: NSWindow?
  private let model = SpectrumModel()
  private var persistentTouchBar: PersistentTouchBarController?

  func applicationDidFinishLaunching(_ notification: Notification) {
    let root = ContentView(model: model)
    let controller = TouchBarWindowController(rootView: root, model: model)
    let window = NSWindow(contentViewController: controller)
    window.title = "SpectrumBar"
    window.setContentSize(NSSize(width: 560, height: 300))
    window.center()
    window.makeKeyAndOrderFront(nil)
    self.window = window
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

final class TouchBarWindowController: NSViewController {
  private let rootView: ContentView
  private let model: SpectrumModel
  private var toggleObservation: AnyCancellable?
  init(rootView: ContentView, model: SpectrumModel) {
    self.rootView = rootView
    self.model = model
    super.init(nibName: nil, bundle: nil)
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  override func loadView() { view = NSHostingView(rootView: rootView) }
  override func viewDidLoad() {
    super.viewDidLoad()
    toggleObservation = model.$touchBarEnabled.dropFirst().receive(on: RunLoop.main).sink {
      [weak self] enabled in
      self?.view.window?.touchBar = enabled ? self?.makeTouchBar() : nil
    }
  }
  override func makeTouchBar() -> NSTouchBar? {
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
extension TouchBarWindowController: NSTouchBarDelegate {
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
    observation = model.$touchBarEnabled.removeDuplicates().receive(on: RunLoop.main).sink {
      [weak self] enabled in
      if enabled { self?.showModal() } else { self?.hideModal() }
    }
  }

  func stop() {
    observation?.cancel()
    observation = nil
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
