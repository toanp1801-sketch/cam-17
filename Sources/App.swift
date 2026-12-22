import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        window = UIWindow(frame: UIScreen.main.bounds)
        window?.rootViewController = MainController()
        window?.makeKeyAndVisible()
        application.isIdleTimerDisabled = true
        return true
    }
}

final class MainController: UIViewController {
    private let camera = Camera()
    private let preview = UIView()
    private let label = UILabel()
    private var recording = false
    private var live = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        preview.frame = view.bounds
        preview.layer.contentsGravity = .resizeAspect
        view.addSubview(preview)

        let bar = UIStackView(arrangedSubviews: [
            button("Quay") { [unowned self] b in
                recording.toggle(); camera.setRecording(recording)
                b.setTitle(recording ? "Dừng" : "Quay", for: .normal)
            },
            button("Live") { [unowned self] b in
                if live { camera.stopLive(); live = false; b.setTitle("Live", for: .normal) }
                else { askStream(b) }
            },
            button("Bố cục") { [unowned self] _ in
                camera.queue.async { self.camera.layout = self.camera.layout == .pip ? .split : .pip }
            },
            button("Đổi cam") { [unowned self] _ in
                camera.queue.async { self.camera.swapped.toggle() }
            },
            button("Mic bật") { [unowned self] b in
                camera.micOn.toggle()
                b.setTitle(camera.micOn ? "Mic bật" : "Mic tắt", for: .normal)
            }
        ])
        bar.distribution = .fillEqually
        label.textColor = .white
        label.textAlignment = .center
        for v in [bar, label] as [UIView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(v)
        }
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            bar.heightAnchor.constraint(equalToConstant: 56),
            label.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor)
        ])

        camera.onPreview = { [weak self] image in self?.preview.layer.contents = image }
        camera.onMessage = { [weak self] text in DispatchQueue.main.async { self?.label.text = text } }
        camera.start()
    }

    private func button(_ title: String, _ action: @escaping (UIButton) -> Void) -> UIButton {
        let b = UIButton(type: .system)
        b.setTitle(title, for: .normal)
        b.tintColor = .white
        b.addAction(UIAction { a in action(a.sender as! UIButton) }, for: .touchUpInside)
        return b
    }

    private func askStream(_ b: UIButton) {
        let alert = UIAlertController(title: "Live RTMP", message: nil, preferredStyle: .alert)
        alert.addTextField { $0.placeholder = "rtmp://máy-chủ/app" }
        alert.addTextField { $0.placeholder = "Stream key"; $0.isSecureTextEntry = true }
        alert.addAction(UIAlertAction(title: "Huỷ", style: .cancel))
        alert.addAction(UIAlertAction(title: "Bắt đầu", style: .default) { [unowned self] _ in
            let url = alert.textFields?[0].text ?? ""
            let key = alert.textFields?[1].text ?? ""
            guard !url.isEmpty, !key.isEmpty else { return }
            live = true; b.setTitle("Tắt live", for: .normal)
            camera.startLive(url: url, key: key)
        })
        present(alert, animated: true)
    }
}
