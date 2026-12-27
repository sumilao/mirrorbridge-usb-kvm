// clang -std=c11 -O2 Tools/InspectUVC.c -framework IOKit -framework CoreFoundation -o .build/inspect-uvc
// .build/inspect-uvc [345f:2131]
// Read only. GetConfigurationDescriptorPtr does not require USBDeviceOpen.
// No USB interface is claimed, no camera session is started, no control is written.
// This reports the card's UVC output modes, not the HDMI input or achieved fps.
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/usb/IOUSBLib.h>
#include <ctype.h>
#include <stdint.h>
#include <stdio.h>

static int64_t number(io_service_t object, CFStringRef key) {
    CFTypeRef value = IORegistryEntryCreateCFProperty(object, key, NULL, 0);
    int64_t result = 0;
    if (value && CFGetTypeID(value) == CFNumberGetTypeID())
        CFNumberGetValue((CFNumberRef)value, kCFNumberSInt64Type, &result);
    if (value) CFRelease(value);
    return result;
}

static uint16_t le16(const uint8_t *b) {
    return (uint16_t)(b[0] | (b[1] << 8));
}

static uint32_t le32(const uint8_t *b) {
    return le16(b) | ((uint32_t)le16(b + 2) << 16);
}

// UVC frame intervals are in units of 100 ns. Preserve the exact intervals
// as well as rounded rates to distinguish e.g. 60000/1001 from 60.
static double fps(uint32_t ticks) {
    return ticks ? 10000000.0 / ticks : 0;
}

static int frame(const uint8_t *d, size_t size) {
    if (size < 26) return -1;
    const int frameBased = d[2] == 0x11;
    const unsigned n = d[frameBased ? 21 : 25];
    if (size < 26u + (n ? n : 3u) * 4u) return -1;
    printf("  #%02u  %4u × %-4u   ", d[3], le16(d + 5), le16(d + 7));
    if (n) {
        for (unsigned i = 0; i < n; i++)
            printf("%s%.3f", i ? " / " : "", fps(le32(d + 26 + 4 * i)));
        printf(" fps  [");
        for (unsigned i = 0; i < n; i++)
            printf("%s%u", i ? ", " : "", le32(d + 26 + 4 * i));
        printf("]");
    } else {
        printf("%.3f…%.3f fps  [%u…%u, step %u]", fps(le32(d + 30)), fps(le32(d + 26)),
               le32(d + 26), le32(d + 30), le32(d + 34));
    }
    printf("  default %.3f fps\n", fps(le32(d + (frameBased ? 17 : 21))));
    return 1;
}

static int parse(const uint8_t *bytes, size_t size) {
    int subclass = 0, expectedFrame = 0, frames = 0;
    for (size_t at = 0; at < size; ) {
        const uint8_t *d = bytes + at;
        size_t len = d[0];
        if (len < 2 || len > size - at) return -1;
        at += len;
        if (d[1] == 4) {  // INTERFACE
            if (len < 9) return -1;
            subclass = d[5] == 14 ? d[6] : 0;
            expectedFrame = 0;
            if (subclass == 2 && d[3] == 0) printf("VideoStreaming interface %u\n", d[2]);
        } else if (subclass == 2 && d[1] == 5 && len >= 7) {
            static const char *types[] = {"control", "isochronous", "bulk", "interrupt"};
            printf("  Endpoint 0x%02x %s %s, packet size %u bytes\n", d[2],
                   d[2] & 0x80 ? "IN" : "OUT", types[d[3] & 3], le16(d + 4) & 0x7ff);
        } else if (subclass == 2 && d[1] == 0x30 && len >= 6) {
            printf("  SuperSpeed maximum burst: %u packets\n", d[2] + 1);
        } else if (d[1] == 0x24 && len >= 3) {  // CS_INTERFACE
            if (subclass == 1 && d[2] == 1 && len >= 5)
                printf("UVC %x.%02x\n", d[4], d[3]);
            if (subclass != 2) continue;
            switch (d[2]) {
                case 0x04:  // VS_FORMAT_UNCOMPRESSED
                case 0x10: { // VS_FORMAT_FRAME_BASED
                    if (len < 23) return -1;
                    char code[] = "????";
                    for (int i = 0; i < 4; i++) if (isprint(d[5+i])) code[i] = (char)d[5+i];
                    printf("Format #%u  %s  %u bpp  %u modes\n", d[3], code, d[21], d[4]);
                    expectedFrame = d[2] + 1;
                    break;
                }
                case 0x06: // VS_FORMAT_MJPEG
                    if (len < 7) return -1;
                    printf("Format #%u  MJPEG  %u modes\n", d[3], d[4]);
                    expectedFrame = 0x07;
                    break;
                case 0x05: case 0x07: case 0x11:
                    if (d[2] != expectedFrame || frame(d, len) < 0) return -1;
                    frames++;
                    break;
                case 0x01: // VS_INPUT_HEADER
                    if (len >= 4) printf("Advertised video formats: %u\n", d[3]);
                    break;
                case 0x03: case 0x0d: break; // Still image / color matching
                default:
                    printf("  Unparsed VideoStreaming descriptor 0x%02x\n", d[2]);
                    break;
            }
        }
    }
    return frames;
}

static int inspect(io_service_t service) {
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    IOReturn result = IOCreatePlugInInterfaceForService(service, kIOUSBDeviceUserClientTypeID,
                                                        kIOCFPlugInInterfaceID, &plugin, &score);
    if (result != kIOReturnSuccess || !plugin) {
        fprintf(stderr, "Cannot obtain USB descriptor reader: 0x%08x\n", result);
        return 1;
    }
    IOUSBDeviceInterface **device = NULL;
    HRESULT hr = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID100),
                                          (LPVOID *)&device);
    IODestroyPlugInInterface(plugin);
    if (hr || !device) {
        fprintf(stderr, "No USB device interface: 0x%08x\n", hr);
        return 1;
    }
    UInt8 count = 0;
    result = (*device)->GetNumberOfConfigurations(device, &count);
    int frames = 0;
    for (unsigned i = 0; !result && i < count; i++) {
        IOUSBConfigurationDescriptorPtr config = NULL;
        result = (*device)->GetConfigurationDescriptorPtr(device, (UInt8)i, &config);
        if (result || !config) break;
        const uint8_t *bytes = (const uint8_t *)config;
        size_t total = le16(bytes + 2);
        printf("Configuration %u (%zu bytes)\n", config->bConfigurationValue, total);
        int parsed = parse(bytes, total);
        if (parsed < 0) {
            fprintf(stderr, "Malformed configuration descriptor\n");
            frames = -1;
            break;
        }
        frames += parsed;
    }
    (*device)->Release(device);
    if (result) fprintf(stderr, "USB descriptor error: 0x%08x\n", result);
    if (!frames) fprintf(stderr, "No supported UVC frame descriptors\n");
    return (result != 0 || frames <= 0);
}

int main(int argc, char **argv) {
    unsigned vid = 0x345f, pid = 0x2131;
    char extra;
    if (argc > 2 || (argc == 2 && sscanf(argv[1], "%4x:%4x%c", &vid, &pid, &extra) != 2)) {
        fprintf(stderr, "Usage: %s [vvvv:pppp]\n", argv[0]);
        return 2;
    }
    io_iterator_t devices = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"),
                                     &devices) != KERN_SUCCESS) {
        fprintf(stderr, "USB enumeration failed\n");
        return 1;
    }
    int found = 0, failed = 0;
    io_service_t device;
    while ((device = IOIteratorNext(devices))) {
        if (number(device, CFSTR("idVendor")) == vid && number(device, CFSTR("idProduct")) == pid) {
            io_name_t name = {0};
            IORegistryEntryGetName(device, name);
            printf("%s  %04x:%04x  port 0x%08x", name, vid, pid, (unsigned)number(device, CFSTR("locationID")));
            int64_t link = number(device, CFSTR("UsbLinkSpeed"));
            if (link > 0) printf("  %.3g Gb/s\n", link / 1e9);
            else printf("  link rate unavailable\n");
            found++;
            failed |= inspect(device);
        }
        IOObjectRelease(device);
    }
    IOObjectRelease(devices);
    if (!found) fprintf(stderr, "No device %04x:%04x\n", vid, pid);
    return !found || failed;
}
