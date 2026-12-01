#ifndef FAN_CHECK_SMC_H
#define FAN_CHECK_SMC_H
#include <stdbool.h>
#include <stdint.h>

typedef uint32_t FCSMCConnection;
FCSMCConnection fc_smc_open(void);
void fc_smc_close(FCSMCConnection connection);
bool fc_smc_read_byte(FCSMCConnection connection, const char key[4], uint8_t *value);
bool fc_smc_read_float(FCSMCConnection connection, const char key[4], float *value);
bool fc_smc_set_fan_mode(FCSMCConnection connection, unsigned fan, uint8_t mode);
bool fc_smc_set_fan_target(FCSMCConnection connection, unsigned fan, float rpm);

// Registers on the current run loop. The callback finishes before sleep is acknowledged.
typedef void (*FCPowerHandler)(void *context, bool sleeping);
bool fc_watch_power(FCPowerHandler handler, void *context);

#endif
