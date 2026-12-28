#pragma once

#include <cstdint>
#include <mach/kern_return.h>
#include <mach/message.h>
#include <mach/thread_status.h>

/* The caller owns a buffer of MAX(sendSize, receiveSize, sizeof(header))
 * bytes and completes reply-port/message-ID bookkeeping after this call. */
bool HandleGuestSimpleMachMessage(
    mach_msg_header_t *message, mach_msg_size_t sendSize,
    mach_msg_size_t receiveSize, mach_msg_bits_t requestBits,
    mach_msg_return_t *result);

using GuestThreadPortValidator = bool (*)(mach_port_t threadPort);
using GuestExceptionModeNotifier = void (*)(mach_port_t threadPort, bool enabled);

void ConfigureGuestExceptionPortHooks(
    GuestThreadPortValidator isKnownThread,
    GuestExceptionModeNotifier onBadAccessModeChanged);

/* Handles task/thread_{get,set,swap}_exception_ports MIG messages.
 * Task ports remain isolated (except Mono's exact signal-forwarder probe).
 * Thread ports support EXC_MASK_BAD_ACCESS / EXCEPTION_DEFAULT delivery for
 * native guest threads when hooks are configured. */
bool HandleGuestExceptionPortMessage(
    mach_msg_header_t *message, mach_msg_size_t sendSize,
    mach_msg_size_t receiveSize, mach_msg_bits_t requestBits,
    mach_msg_return_t *result);

bool HasAnyGuestBadAccessExceptionPort();
bool GuestThreadHasBadAccessExceptionPort(mach_port_t threadPort);
bool IsGuestExceptionPassThroughMessage(const mach_msg_header_t *header);
void FinalizeReceivedGuestExceptionMessage(
    mach_msg_header_t *header, mach_msg_size_t receiveSize,
    mach_msg_return_t result);
void ClearGuestThreadExceptionPorts(mach_port_t threadPort);

bool CopyGuestExceptionThreadState(
    mach_port_t target, thread_state_flavor_t flavor,
    mach_msg_type_number_t capacity, uint32_t *state,
    mach_msg_type_number_t *count);
bool SetGuestExceptionThreadState(
    mach_port_t target, thread_state_flavor_t flavor,
    const uint32_t *state, mach_msg_type_number_t count);

bool DeliverGuestBadAccessException(
    mach_port_t threadPort, uint32_t regs[16], uint32_t &cpsr,
    uint32_t faultAddress, bool isWrite, kern_return_t kernCode,
    bool *stateModified);
