//
//  NetworkMonitor.swift
//  Audara
//
//  Lightweight network reachability helper for auto-download gating
//

import Foundation
import Network

final class NetworkMonitor: ObservableObject {

    static let shared = NetworkMonitor()

    @Published private(set) var isOnWiFi: Bool = false
    @Published private(set) var isConnected: Bool = false

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.audara.networkmonitor")

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let onWiFi = path.usesInterfaceType(.wifi)
            let connected = path.status == .satisfied
            DispatchQueue.main.async {
                self?.isOnWiFi = onWiFi
                self?.isConnected = connected
            }
        }
        monitor.start(queue: queue)
        isOnWiFi = monitor.currentPath.usesInterfaceType(.wifi)
        isConnected = monitor.currentPath.status == .satisfied
    }
}
