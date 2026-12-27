// Standalone CH9329 V1.8 configuration reader. Keep separate from the KVM app.
// clang -std=c11 -O2 Tools/ReadMode.c -framework IOKit -framework CoreFoundation -o .build/read-mode
//
// Source: WCH CH9329EVT.ZIP, https://file.wch.cn/download/file?id=279
// CH9329DBG/Windows/LIB/CH9329DLL.H defines USBDevInfo and CH9329GetCFG.
// The 64-byte path of WCH's CH9329GetCFG and CH9329Test_CfgTool both
// select 32 bytes via HID SET_REPORT(Output), then GET_REPORT(Input).
// Only the first read selector is used here. No UART data, configuration
// write, reset, exclusive access, interrupt transfer or driver detachment.
// The USB query has no UART 57 AB header or additive checksum.

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/usb/IOUSBLib.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static int number(io_service_t device, CFStringRef key) {
    CFTypeRef value = IORegistryEntryCreateCFProperty(device, key, NULL, 0);
    int result = -1;
    if (value && CFGetTypeID(value) == CFNumberGetTypeID()) {
        if (!CFNumberGetValue(value, kCFNumberIntType, &result)) result = -1;
    }
    if (value) CFRelease(value);
    return result;
}

static bool matches(io_service_t device) {
    int product=number(device, CFSTR("idProduct"));
    if (number(device, CFSTR("idVendor")) != 0x1a86 ||
        (product != 0xe429 && product != 0xe129) ||
        number(device, CFSTR("bcdDevice")) != 0x3800) return false;

    CFTypeRef name = IORegistryEntryCreateCFProperty(device, CFSTR("USB Product Name"), NULL, 0);
    bool ok = name && CFEqual(name, CFSTR("WCH UART TO KB-MS_V1.8"));
    if (name) CFRelease(name);
    if (!ok) return false;

    // Vendor interface 0 (custom HID) or 3 (composite), vendor page FFA0, no report IDs, 64-byte reports.
    static const uint8_t expected[] = {
        0x06,0xa0,0xff,0x09,0x01,0xa1,0x01,0x09,0x01,0x15,0x00,0x26,0xff,0x00,
        0x75,0x08,0x95,0x40,0x81,0x02,0x09,0x02,0x75,0x08,0x95,0x40,0x91,0x02,
        0x09,0x03,0x75,0x08,0x95,0x40,0xb1,0x02,0xc0
    };
    io_iterator_t it=0;
    ok=false;
    if (IORegistryEntryGetChildIterator(device, kIOServicePlane, &it) != KERN_SUCCESS) return false;
    io_service_t service;
    while ((service=IOIteratorNext(it))) {
        if (number(service,CFSTR("bInterfaceNumber")) == (product == 0xe129 ? 3 : 0)) {
            CFTypeRef desc=IORegistryEntrySearchCFProperty(service,kIOServicePlane,
                CFSTR("ReportDescriptor"),NULL,kIORegistryIterateRecursively);
            ok=desc && CFGetTypeID(desc)==CFDataGetTypeID() && CFDataGetLength(desc)==sizeof expected &&
                memcmp(CFDataGetBytePtr(desc),expected,sizeof expected)==0;
            if (desc) CFRelease(desc);
        }
        IOObjectRelease(service);
    }
    IOObjectRelease(it);
    return ok;
}

static bool readFirstBlock(IOUSBDeviceInterface182 **usb, uint16_t vendorInterface, uint8_t result[64]) {
    // Windows HID prefixes report ID 0. On the wire the first byte is A0.
    uint8_t selector[64] = {0xa0, 0x00, 0x20};
    IOUSBDevRequestTO select = {
        .bmRequestType = 0x21, .bRequest = 9, .wValue = 0x0200, .wIndex = vendorInterface,
        .wLength = 64, .pData = selector, .noDataTimeout = 500, .completionTimeout = 1000
    };
    IOReturn status = (*usb)->DeviceRequestTO(usb, &select);
    if (status != kIOReturnSuccess || select.wLenDone != 64) {
        fprintf(stderr, "无法请求读取配置（0x%08x，%u 字节）\n", status, select.wLenDone);
        return false;
    }
    usleep(100000);
    IOUSBDevRequestTO get = {
        .bmRequestType = 0xa1, .bRequest = 1, .wValue = 0x0100, .wIndex = vendorInterface,
        .wLength = 64, .pData = result, .noDataTimeout = 500, .completionTimeout = 1000
    };
    status = (*usb)->DeviceRequestTO(usb, &get);
    if (status != kIOReturnSuccess || get.wLenDone < 32 || get.wLenDone > 64) {
        fprintf(stderr, "未读到完整配置（0x%08x，%u 字节）\n", status, get.wLenDone);
        return false;
    }
    return true;
}

static bool showMode(const uint8_t data[64]) {
    // USBDevInfo starts with Head_Flag[3]. Mode bit 7 indicates pin selection.
    uint8_t work = data[3], uart = data[4];
    uint32_t baud = ((uint32_t)data[6] << 24) | ((uint32_t)data[7] << 16) |
                    ((uint32_t)data[8] << 8) | data[9];
    if ((work & 0x7f) > 3 || (uart & 0x7f) > 3 || baud < 1200 || baud > 115200) {
        fprintf(stderr, "配置格式无法确认，未解析设备模式。\n");
        return false;
    }
    const char *workNames[] = {"复合键鼠与自定义 HID", "键盘", "键鼠", "自定义 HID"};
    const char *uartNames[] = {"协议传输", "ASCII", "透传", "未公开的模式值"};
    printf("CH9329 V1.8\n");
    printf("USB 工作模式 %u（%s，0x%02X）\n", work & 3, workNames[work & 3], work);
    printf("串口模式 %u（%s，0x%02X）\n", uart & 3, uartNames[uart & 3], uart);
    printf("串口地址 0x%02X，波特率 %u\n", data[5], baud);
    return true;
}

int main(void) {
    io_iterator_t iter = IO_OBJECT_NULL;
    CFMutableDictionaryRef match = IOServiceMatching("IOUSBHostDevice");
    if (!match || IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter) != kIOReturnSuccess) {
        fprintf(stderr, "无法枚举 USB 设备。\n");
        return 1;
    }
    io_service_t target = IO_OBJECT_NULL, candidate;
    unsigned count = 0;
    while ((candidate = IOIteratorNext(iter))) {
        if (matches(candidate) && ++count == 1) target = candidate;
        else IOObjectRelease(candidate);
    }
    bool valid = IOIteratorIsValid(iter);
    IOObjectRelease(iter);
    if (!valid || count != 1) {
        if (target) IOObjectRelease(target);
        fprintf(stderr, "需要恰好一个匹配的 CH9329 V1.8 设备（1A86:E429 或 1A86:E129）。\n");
        return 1;
    }
    uint16_t vendorInterface = number(target, CFSTR("idProduct")) == 0xe129 ? 3 : 0;
    IOCFPlugInInterface **plugin = NULL;
    IOUSBDeviceInterface182 **usb = NULL;
    SInt32 score = 0;
    IOReturn status = IOCreatePlugInInterfaceForService(target, kIOUSBDeviceUserClientTypeID,
                                                        kIOCFPlugInInterfaceID, &plugin, &score);
    IOObjectRelease(target);
    if (status != kIOReturnSuccess || !plugin) {
        fprintf(stderr, "无法访问 USB 设备（0x%08x）。\n", status);
        return 1;
    }
    HRESULT hr = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID182),
                                           (LPVOID *)&usb);
    (*plugin)->Release(plugin);
    if (hr != S_OK || !usb) {
        fprintf(stderr, "无法取得 USB 控制接口。\n");
        return 1;
    }
    uint8_t data[64] = {0};
    bool success = readFirstBlock(usb, vendorInterface, data);
    (*usb)->Release(usb);
    return success && showMode(data) ? 0 : 1;
}
