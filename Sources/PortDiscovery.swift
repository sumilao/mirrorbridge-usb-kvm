import Foundation
import IOKit

struct PortDiscovery {
    struct Port: Identifiable, Equatable {
        let id: String
        let vid: Int
        let pid: Int
        var name: String { String(id.dropFirst("/dev/cu.".count)) }
        var wch: Bool { vid == 0x1a86 && [0x7523, 0x55d3, 0x55d4, 0x5523].contains(pid) }
    }
    var ports = [Port]()
    var hidInstead = false

    init() {
        let paths = SerialPort.paths()
        var ids: [String:(Int,Int)] = [:]
        var iterator: io_iterator_t = 0
        if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOSerialBSDClient"), &iterator) == KERN_SUCCESS {
            defer { IOObjectRelease(iterator) }
            while case let service = IOIteratorNext(iterator), service != 0 {
                defer { IOObjectRelease(service) }
                func read(_ key: String) -> AnyObject? {
                    IORegistryEntrySearchCFProperty(service, kIOServicePlane, key as CFString,
                        kCFAllocatorDefault, IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
                }
                if let path = read("IOCalloutDevice") as? String, let vid = read("idVendor") as? Int,
                   let pid = read("idProduct") as? Int {
                    ids[path] = (vid, pid)
                }
            }
        }
        ports = paths.map { Port(id: $0, vid: ids[$0]?.0 ?? 0, pid: ids[$0]?.1 ?? 0) }
        for pid in [0xe129, 0xe229, 0xe329, 0xe429] {
            let match = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary
            match["idVendor"] = 0x1a86
            match["idProduct"] = pid
            let device = IOServiceGetMatchingService(kIOMainPortDefault, match as CFDictionary)
            if device != 0 {
                hidInstead = true
                IOObjectRelease(device)
                break
            }
        }
    }
}
