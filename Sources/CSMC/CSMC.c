#include "CSMC.h"
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOMessage.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <math.h>
#include <stddef.h>
#include <string.h>
#include <unistd.h>

enum { SMC_SELECTOR = 2, SMC_READ = 5, SMC_WRITE = 6, SMC_INFO = 9 };
#define SMC_UI8 UINT32_C(0x75693820)
#define SMC_FLOAT UINT32_C(0x666c7420)

typedef struct {
    uint32_t size;
    uint32_t type;
    uint8_t attributes;
} KeyInfo;

typedef struct {
    uint32_t key;
    uint8_t version[6];
    uint8_t padding[2];
    uint8_t power_limits[16];
    KeyInfo info;
    uint8_t result;
    uint8_t status;
    uint8_t command;
    uint32_t data;
    uint8_t bytes[32];
} Request;

_Static_assert(sizeof(Request) == 80, "Unexpected SMC request size");
_Static_assert(offsetof(Request, command) == 42, "Unexpected command offset");
_Static_assert(offsetof(Request, bytes) == 48, "Unexpected data offset");

FCSMCConnection fc_smc_open(void) {
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!service) return 0;
    io_connect_t connection = 0;
    kern_return_t result = IOServiceOpen(service, mach_task_self(), 0, &connection);
    IOObjectRelease(service);
    return result == KERN_SUCCESS ? connection : 0;
}

void fc_smc_close(FCSMCConnection connection) {
    if (connection) IOServiceClose(connection);
}

static bool exchange(io_connect_t connection, const Request *request, Request *reply) {
    memset(reply, 0, sizeof(*reply));
    size_t size = sizeof(*reply);
    kern_return_t result = IOConnectCallStructMethod(
        connection, SMC_SELECTOR, request, sizeof(*request), reply, &size
    );
    return result == KERN_SUCCESS && size == sizeof(*reply) && reply->result == 0 && reply->status == 0;
}

static bool read_info(FCSMCConnection connection, const char key[4], uint32_t type,
                      size_t size, Request *request) {
    memset(request, 0, sizeof(*request));
    for (int index = 0; index < 4; index++) {
        request->key = (request->key << 8) | (uint8_t)key[index];
    }
    request->command = SMC_INFO;
    Request reply;
    if (!connection || !exchange(connection, request, &reply) ||
        reply.info.type != type || reply.info.size != size) return false;
    request->info = reply.info;
    return true;
}

static bool read_value(FCSMCConnection connection, const char key[4], uint32_t type,
                       void *value, size_t size) {
    Request request, reply;
    if (!read_info(connection, key, type, size, &request)) return false;
    request.command = SMC_READ;
    if (!exchange(connection, &request, &reply)) return false;
    memcpy(value, reply.bytes, size);
    return true;
}

bool fc_smc_read_byte(FCSMCConnection connection, const char key[4], uint8_t *value) {
    return read_value(connection, key, SMC_UI8, value, sizeof(*value));
}

bool fc_smc_read_float(FCSMCConnection connection, const char key[4], float *value) {
    return read_value(connection, key, SMC_FLOAT, value, sizeof(*value));
}

static bool write_value(FCSMCConnection connection, const char key[4], uint32_t type,
                        const void *value, size_t size) {
    Request request, reply;
    if (geteuid() != 0 || !read_info(connection, key, type, size, &request)) return false;
    request.command = SMC_WRITE;
    memcpy(request.bytes, value, size);
    return exchange(connection, &request, &reply);
}

bool fc_smc_set_fan_mode(FCSMCConnection connection, unsigned fan, uint8_t mode) {
    if (fan > 1 || mode > 1) return false;
    char key[4] = {'F', (char)('0' + fan), 'M', 'd'};
    return write_value(connection, key, SMC_UI8, &mode, sizeof(mode));
}

bool fc_smc_set_fan_target(FCSMCConnection connection, unsigned fan, float rpm) {
    if (fan > 1 || !isfinite(rpm)) return false;
    char key[4] = {'F', (char)('0' + fan), 'M', 'n'};
    float minimum, maximum;
    if (!fc_smc_read_float(connection, key, &minimum)) return false;
    key[3] = 'x';
    if (!fc_smc_read_float(connection, key, &maximum)) return false;
    if (!isfinite(minimum) || !isfinite(maximum) || minimum < 500 || maximum > 10000 ||
        maximum <= minimum || rpm < minimum || rpm > maximum) return false;
    key[2] = 'T';
    key[3] = 'g';
    return write_value(connection, key, SMC_FLOAT, &rpm, sizeof(rpm));
}

static io_connect_t power_port;
static IONotificationPortRef notification_port;
static io_object_t notifier;
static FCPowerHandler power_handler;

static void power_changed(void *context, io_service_t service, natural_t event, void *argument) {
    (void)service;
    if (event == kIOMessageSystemWillSleep) power_handler(context, true);
    if (event == kIOMessageSystemHasPoweredOn) power_handler(context, false);
    if (event == kIOMessageCanSystemSleep || event == kIOMessageSystemWillSleep) {
        IOAllowPowerChange(power_port, (long)argument);
    }
}

bool fc_watch_power(FCPowerHandler handler, void *context) {
    if (power_port || !handler) return false;
    power_handler = handler;
    power_port = IORegisterForSystemPower(context, &notification_port, power_changed, &notifier);
    if (!power_port || !notification_port) return false;
    CFRunLoopSourceRef source = IONotificationPortGetRunLoopSource(notification_port);
    if (!source) return false;
    CFRunLoopAddSource(CFRunLoopGetCurrent(), source, kCFRunLoopCommonModes);
    return true;
}
