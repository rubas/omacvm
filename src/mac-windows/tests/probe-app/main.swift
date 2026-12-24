// An iOS app for measuring: the whole screen turns black or white with each
// touch, and with "-list" it shows a long list to scroll.
import UIKit

final class Flash: UIViewController {
    override func viewDidLoad() { view.backgroundColor = .white }
    override func touchesBegan(_: Set<UITouch>, with _: UIEvent?) {
        view.backgroundColor = view.backgroundColor == .white ? .black : .white
    }
    override var prefersStatusBarHidden: Bool { true }
}

final class List: UITableViewController {
    override func viewDidLoad() { tableView.register(UITableViewCell.self, forCellReuseIdentifier: "row") }
    override func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int { 2000 }
    override func tableView(_ table: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        let cell = table.dequeueReusableCell(withIdentifier: "row", for: path)
        var content = cell.defaultContentConfiguration()
        content.text = "Row \(path.row)"
        content.secondaryText = "The quick brown fox jumps over the lazy dog"
        content.image = UIImage(systemName: ["star.fill", "heart.fill", "bolt.fill", "leaf.fill", "flame.fill"][path.row % 5])
        content.imageProperties.tintColor = [.systemYellow, .systemPink, .systemBlue, .systemGreen, .systemOrange][path.row % 5]
        cell.contentConfiguration = content
        return cell
    }
}

final class Scene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    func scene(_ scene: UIScene, willConnectTo _: UISceneSession, options _: UIScene.ConnectionOptions) {
        window = UIWindow(windowScene: scene as! UIWindowScene)
        window?.rootViewController = CommandLine.arguments.contains("-list") ? List() : Flash()
        window?.makeKeyAndVisible()
    }
}

final class App: UIResponder, UIApplicationDelegate {
    func application(_: UIApplication, configurationForConnecting session: UISceneSession, options _: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let scene = UISceneConfiguration(name: nil, sessionRole: session.role)
        scene.delegateClass = Scene.self
        return scene
    }
}

UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(App.self))
