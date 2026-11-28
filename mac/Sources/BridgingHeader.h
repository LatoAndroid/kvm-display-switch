#ifndef BRIDGING_HEADER_H
#define BRIDGING_HEADER_H

#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CGSession.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <IOKit/IOMessage.h>

static const natural_t KVMCanSystemSleep = kIOMessageCanSystemSleep;
static const natural_t KVMSystemWillSleep = kIOMessageSystemWillSleep;
static const natural_t KVMSystemWillNotSleep = kIOMessageSystemWillNotSleep;
static const natural_t KVMSystemWillPowerOn = kIOMessageSystemWillPowerOn;
static const natural_t KVMSystemHasPoweredOn = kIOMessageSystemHasPoweredOn;

static inline Boolean KVMIsConsoleSession(void) {
    CFDictionaryRef session = CGSessionCopyCurrentDictionary();
    if (session == NULL) return false;
    Boolean active = CFDictionaryGetValue(session, kCGSessionOnConsoleKey) == kCFBooleanTrue &&
                     CFDictionaryGetValue(session, kCGSessionLoginDoneKey) == kCFBooleanTrue;
    CFRelease(session);
    return active;
}

typedef CFTypeRef IOAVServiceRef;

extern IOAVServiceRef IOAVServiceCreateWithService(CFAllocatorRef allocator, io_service_t service);
extern IOReturn IOAVServiceReadI2C(IOAVServiceRef service, uint32_t chipAddress, uint32_t offset, void *outputBuffer, uint32_t outputBufferSize);
extern IOReturn IOAVServiceWriteI2C(IOAVServiceRef service, uint32_t chipAddress, uint32_t offset, void *inputBuffer, uint32_t inputBufferSize);

#endif
