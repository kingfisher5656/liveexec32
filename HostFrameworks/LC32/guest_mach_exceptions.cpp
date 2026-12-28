#include "guest_mach_messages.h"

#include <mach/mach.h>
#include <mach/mig_errors.h>
#include <mach/ndr.h>
#include <atomic>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <unordered_map>

namespace {
// iOS 10.3 task/thread exception-port APIs share these ARM32 wire layouts:
// set/swap carry a copy-send descriptor; get is a simple request.
struct __attribute__((packed, aligned(4))) ExceptionPortRequest32 {
    mach_msg_header_t head;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t port;
    NDR_record_t ndr;
    exception_mask_t mask;
    exception_behavior_t behavior;
    thread_state_flavor_t flavor;
};
struct __attribute__((packed, aligned(4))) ExceptionQuery32 {
    mach_msg_header_t head;
    NDR_record_t ndr;
    exception_mask_t mask;
};
// iOS 10.3 thread_get_exception_ports (msgh_id 3614) complex reply prefix.
// Followed immediately by masks[masksCnt], old_behaviors[masksCnt], and
// old_flavors[masksCnt] (3 * 4 * masksCnt bytes).
struct __attribute__((packed, aligned(4))) ThreadGetExceptionPortsReply32 {
    mach_msg_header_t Head;
    mach_msg_body_t msgh_body;
    mach_msg_port_descriptor_t old_handlers[32];
    NDR_record_t NDR;
    mach_msg_type_number_t masksCnt;
};
// ARM32 exception_raise (msgh_id 2401, EXCEPTION_DEFAULT) request layout.
struct __attribute__((packed, aligned(4))) ExceptionRaiseRequest32 {
    mach_msg_header_t Head;
    mach_msg_body_t msgh_body;
    mach_msg_port_descriptor_t thread;
    mach_msg_port_descriptor_t task;
    NDR_record_t NDR;
    exception_type_t exception;
    mach_msg_type_number_t codeCnt;
    int32_t code[2];
};
static_assert(sizeof(ExceptionPortRequest32) == 60);
static_assert(sizeof(ExceptionQuery32) == 36);
static_assert(sizeof(ThreadGetExceptionPortsReply32) == 0x1a8);
static_assert(sizeof(ExceptionRaiseRequest32) == 76);
static_assert(sizeof(mig_reply_error_t) == 36);

struct RegisteredExceptionPort {
    exception_mask_t mask = 0;
    mach_port_t port = MACH_PORT_NULL;
    exception_behavior_t behavior = 0;
    thread_state_flavor_t flavor = 0;
};

struct SuspendedExceptionState {
    uint32_t regs[16] = {};
    uint32_t cpsr = 0;
    uint32_t exception = 0;
    uint32_t fsr = 0;
    uint32_t far = 0;
    bool modified = false;
};

std::mutex gExceptionMutex;
std::mutex gModeNotifyMutex;
GuestThreadPortValidator gIsKnownThread = nullptr;
GuestExceptionModeNotifier gOnBadAccessModeChanged = nullptr;
std::unordered_map<mach_port_t, RegisteredExceptionPort> gThreadBadAccessPorts;
std::unordered_map<mach_port_t, uint32_t> gPassThroughPortRefs;
std::unordered_map<mach_port_t, SuspendedExceptionState> gSuspendedStates;
std::atomic<uint32_t> gRegisteredBadAccessCount{0};
std::atomic<uint32_t> gPassThroughPortCount{0};
std::atomic<uint32_t> gInFlightReplyCount{0};

void RetainPassThroughPortLocked(mach_port_t port) {
    if (!MACH_PORT_VALID(port)) return;
    if (++gPassThroughPortRefs[port] == 1) {
        gPassThroughPortCount.fetch_add(1, std::memory_order_release);
    }
}

void ReleasePassThroughPortLocked(mach_port_t port) {
    if (!MACH_PORT_VALID(port)) return;
    auto it = gPassThroughPortRefs.find(port);
    if (it == gPassThroughPortRefs.end()) return;
    if (--it->second == 0) {
        gPassThroughPortRefs.erase(it);
        gPassThroughPortCount.fetch_sub(1, std::memory_order_release);
    }
}

bool IsSupportedThreadBadAccessFlavor(thread_state_flavor_t flavor) {
    return flavor == ARM_THREAD_STATE ||
        flavor == ARM_THREAD_STATE32 ||
        flavor == THREAD_STATE_NONE;
}

// Mono's Darwin runtime (Unity iPhone 1.x, e.g. Ravensword) runs
//   g_assert(task_set_exception_ports(mach_task_self(), EXC_MASK_BAD_ACCESS,
//            port, EXCEPTION_DEFAULT, MACHINE_THREAD_STATE) == KERN_SUCCESS)
// in macosx_register_exception_handler (mini-darwin.c). Its handler,
// catch_exception_raise, only answers KERN_FAILURE so the kernel turns each
// fault into the BSD signal Mono really handles. Never delivering anything to
// that port is therefore what the guest expects, so this exact registration
// is accepted (nothing is forwarded to the host task). Crash reporters use
// wider masks, other behaviors or swap/get, and still get KERN_NOT_SUPPORTED.
bool IsMonoSignalForwarderRegistration(const ExceptionPortRequest32 &request) {
    return request.head.msgh_id == 3413 &&
        request.mask == EXC_MASK_BAD_ACCESS &&
        request.behavior == EXCEPTION_DEFAULT &&
        request.flavor == ARM_THREAD_STATE;
}
}

void ConfigureGuestExceptionPortHooks(
        GuestThreadPortValidator isKnownThread,
        GuestExceptionModeNotifier onBadAccessModeChanged) {
    std::lock_guard<std::mutex> lock(gExceptionMutex);
    gIsKnownThread = isKnownThread;
    gOnBadAccessModeChanged = onBadAccessModeChanged;
}

bool HasAnyGuestBadAccessExceptionPort() {
    return gRegisteredBadAccessCount.load(std::memory_order_acquire) != 0;
}

bool GuestThreadHasBadAccessExceptionPort(mach_port_t threadPort) {
    if (!MACH_PORT_VALID(threadPort) || !HasAnyGuestBadAccessExceptionPort()) {
        return false;
    }
    std::lock_guard<std::mutex> lock(gExceptionMutex);
    return gThreadBadAccessPorts.find(threadPort) != gThreadBadAccessPorts.end();
}

bool IsGuestExceptionPassThroughMessage(const mach_msg_header_t *header) {
    if (!header || !MACH_PORT_VALID(header->msgh_remote_port)) {
        return false;
    }
    if (gInFlightReplyCount.load(std::memory_order_acquire) != 0 &&
            (header->msgh_id == 2501 || header->msgh_id == 2502 ||
             header->msgh_id == 2503)) {
        return true;
    }
    if (gPassThroughPortCount.load(std::memory_order_acquire) == 0) {
        return false;
    }
    std::lock_guard<std::mutex> lock(gExceptionMutex);
    return gPassThroughPortRefs.find(header->msgh_remote_port) !=
        gPassThroughPortRefs.end();
}

void FinalizeReceivedGuestExceptionMessage(
        mach_msg_header_t *header, mach_msg_size_t receiveSize,
        mach_msg_return_t result) {
    if (result != MACH_MSG_SUCCESS || !header ||
            gInFlightReplyCount.load(std::memory_order_acquire) == 0) {
        return;
    }
    if (receiveSize < sizeof(ExceptionRaiseRequest32) ||
            header->msgh_id != 2401 ||
            header->msgh_size != sizeof(ExceptionRaiseRequest32) ||
            (header->msgh_bits & MACH_MSGH_BITS_COMPLEX) != 0) {
        return;
    }
    ExceptionRaiseRequest32 req = {};
    std::memcpy(&req, header, sizeof(req));
    if (req.msgh_body.msgh_descriptor_count != 2 ||
            req.thread.type != MACH_MSG_PORT_DESCRIPTOR ||
            req.task.type != MACH_MSG_PORT_DESCRIPTOR ||
            req.task.name != mach_task_self() ||
            req.exception != EXC_BAD_ACCESS) {
        return;
    }
    bool matchesInFlight = false;
    {
        std::lock_guard<std::mutex> lock(gExceptionMutex);
        matchesInFlight =
            gPassThroughPortRefs.find(header->msgh_local_port) !=
                gPassThroughPortRefs.end() &&
            gSuspendedStates.find(req.thread.name) != gSuspendedStates.end();
    }
    if (!matchesInFlight) {
        return;
    }

    // Restore the complex header bit and match kernel COPY_SEND refcount
    // semantics for standard exc_server handlers that deallocate thread/task,
    // while capping urefs so handlers that do not deallocate cannot overflow.
    header->msgh_bits |= MACH_MSGH_BITS_COMPLEX;
    const auto retainSendRightBounded = [](mach_port_t port) {
        if (!MACH_PORT_VALID(port)) return;
        mach_port_urefs_t refs = 0;
        if (mach_port_get_refs(mach_task_self(), port,
                MACH_PORT_RIGHT_SEND, &refs) == KERN_SUCCESS &&
                refs < 0x8000) {
            (void)mach_port_mod_refs(mach_task_self(), port,
                MACH_PORT_RIGHT_SEND, 1);
        }
    };
    retainSendRightBounded(req.thread.name);
    retainSendRightBounded(req.task.name);
}

void ClearGuestThreadExceptionPorts(mach_port_t threadPort) {
    if (!MACH_PORT_VALID(threadPort)) return;
    mach_port_t oldPort = MACH_PORT_NULL;
    {
        std::lock_guard<std::mutex> lock(gExceptionMutex);
        auto it = gThreadBadAccessPorts.find(threadPort);
        if (it != gThreadBadAccessPorts.end()) {
            oldPort = it->second.port;
            gThreadBadAccessPorts.erase(it);
            gRegisteredBadAccessCount.fetch_sub(1, std::memory_order_release);
            ReleasePassThroughPortLocked(oldPort);
        }
        gSuspendedStates.erase(threadPort);
    }
    if (MACH_PORT_VALID(oldPort)) {
        (void)mach_port_deallocate(mach_task_self(), oldPort);
    }
}

bool CopyGuestExceptionThreadState(
        mach_port_t target, thread_state_flavor_t flavor,
        mach_msg_type_number_t capacity, uint32_t *state,
        mach_msg_type_number_t *count) {
    if (!MACH_PORT_VALID(target) || !state || !count) return false;
    std::lock_guard<std::mutex> lock(gExceptionMutex);
    auto it = gSuspendedStates.find(target);
    if (it == gSuspendedStates.end()) return false;
    const SuspendedExceptionState &saved = it->second;
    if (flavor == ARM_EXCEPTION_STATE) {
        if (capacity < 3) return false;
        state[0] = saved.exception;
        state[1] = saved.fsr;
        state[2] = saved.far;
        *count = 3;
        return true;
    }
    if (flavor == ARM_THREAD_STATE || flavor == ARM_THREAD_STATE32) {
        if (capacity < 17) return false;
        std::memcpy(state, saved.regs, sizeof(saved.regs));
        state[16] = saved.cpsr;
        *count = 17;
        return true;
    }
    return false;
}

bool SetGuestExceptionThreadState(
        mach_port_t target, thread_state_flavor_t flavor,
        const uint32_t *state, mach_msg_type_number_t count) {
    if (!MACH_PORT_VALID(target) || !state) return false;
    if ((flavor != ARM_THREAD_STATE && flavor != ARM_THREAD_STATE32) ||
            count != 17) {
        return false;
    }
    std::lock_guard<std::mutex> lock(gExceptionMutex);
    auto it = gSuspendedStates.find(target);
    if (it == gSuspendedStates.end()) return false;
    SuspendedExceptionState &saved = it->second;
    std::memcpy(saved.regs, state, sizeof(saved.regs));
    saved.cpsr = state[16];
    saved.modified = true;
    return true;
}

bool DeliverGuestBadAccessException(
        mach_port_t threadPort, uint32_t regs[16], uint32_t &cpsr,
        uint32_t faultAddress, bool isWrite, kern_return_t kernCode,
        bool *stateModified) {
    if (stateModified) *stateModified = false;
    if (!MACH_PORT_VALID(threadPort) || !regs) return false;

    mach_port_t exceptionPort = MACH_PORT_NULL;
    {
        std::lock_guard<std::mutex> lock(gExceptionMutex);
        auto it = gThreadBadAccessPorts.find(threadPort);
        if (it == gThreadBadAccessPorts.end() ||
                !MACH_PORT_VALID(it->second.port)) {
            return false;
        }
        exceptionPort = it->second.port;
        if (mach_port_mod_refs(mach_task_self(), exceptionPort,
                MACH_PORT_RIGHT_SEND, 1) != KERN_SUCCESS) {
            return false;
        }
    }

    mach_port_t replyPort = MACH_PORT_NULL;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE,
            &replyPort) != KERN_SUCCESS) {
        (void)mach_port_deallocate(mach_task_self(), exceptionPort);
        return false;
    }

    {
        std::lock_guard<std::mutex> lock(gExceptionMutex);
        SuspendedExceptionState state = {};
        std::memcpy(state.regs, regs, sizeof(state.regs));
        state.cpsr = cpsr;
        // ARMv7 Data Abort: DFSR translation/permission fault, WnR bit 11.
        state.exception = 0;
        state.fsr = isWrite ? 0x805u : 0x5u;
        state.far = faultAddress;
        state.modified = false;
        gSuspendedStates[threadPort] = state;
        RetainPassThroughPortLocked(exceptionPort);
        RetainPassThroughPortLocked(replyPort);
        gInFlightReplyCount.fetch_add(1, std::memory_order_release);
    }

    union {
        ExceptionRaiseRequest32 req;
        struct {
            mig_reply_error_t reply;
            mach_msg_trailer_t trailer;
        } rep;
    } msg = {};
    // Do not set MACH_MSGH_BITS_COMPLEX on the kernel transport: on iOS,
    // mach_task_self() and the host main thread port are immovable control
    // ports and passing them in a kernel MACH_MSG_PORT_DESCRIPTOR triggers
    // EXC_GUARD (ILLEGAL_MOVE / SIGKILL). Transport the 52-byte exception_raise
    // body inline as plain data and restore MACH_MSGH_BITS_COMPLEX on receive
    // in guest_mach_msg_trap via FinalizeReceivedGuestExceptionMessage.
    msg.req.Head.msgh_bits =
        MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE);
    msg.req.Head.msgh_size = sizeof(ExceptionRaiseRequest32);
    msg.req.Head.msgh_remote_port = exceptionPort;
    msg.req.Head.msgh_local_port = replyPort;
    msg.req.Head.msgh_voucher_port = MACH_PORT_NULL;
    msg.req.Head.msgh_id = 2401;
    msg.req.msgh_body.msgh_descriptor_count = 2;
    msg.req.thread.name = threadPort;
    msg.req.thread.disposition = MACH_MSG_TYPE_PORT_SEND;
    msg.req.thread.type = MACH_MSG_PORT_DESCRIPTOR;
    msg.req.task.name = mach_task_self();
    msg.req.task.disposition = MACH_MSG_TYPE_PORT_SEND;
    msg.req.task.type = MACH_MSG_PORT_DESCRIPTOR;
    msg.req.NDR = NDR_record;
    msg.req.exception = EXC_BAD_ACCESS;
    msg.req.codeCnt = 2;
    msg.req.code[0] = kernCode;
    msg.req.code[1] = static_cast<int32_t>(faultAddress);

    mach_msg_return_t mr = mach_msg(
        &msg.req.Head, MACH_SEND_MSG | MACH_RCV_MSG,
        sizeof(ExceptionRaiseRequest32), sizeof(msg.rep),
        replyPort, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
    while (mr == MACH_RCV_INTERRUPTED) {
        mr = mach_msg(
            &msg.rep.reply.Head, MACH_RCV_MSG,
            0, sizeof(msg.rep),
            replyPort, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
    }

    SuspendedExceptionState finalState = {};
    bool hadState = false;
    {
        std::lock_guard<std::mutex> lock(gExceptionMutex);
        gInFlightReplyCount.fetch_sub(1, std::memory_order_release);
        ReleasePassThroughPortLocked(replyPort);
        ReleasePassThroughPortLocked(exceptionPort);
        auto it = gSuspendedStates.find(threadPort);
        if (it != gSuspendedStates.end()) {
            finalState = it->second;
            hadState = true;
            gSuspendedStates.erase(it);
        }
    }

    (void)mach_port_mod_refs(
        mach_task_self(), replyPort, MACH_PORT_RIGHT_RECEIVE, -1);
    (void)mach_port_deallocate(mach_task_self(), exceptionPort);

    const bool handled = mr == MACH_MSG_SUCCESS &&
        msg.rep.reply.Head.msgh_id == 2501 &&
        msg.rep.reply.Head.msgh_size >= sizeof(mig_reply_error_t) &&
        msg.rep.reply.RetCode == KERN_SUCCESS;
    if (handled && hadState && finalState.modified) {
        std::memcpy(regs, finalState.regs, sizeof(finalState.regs));
        cpsr = finalState.cpsr;
        if (stateModified) *stateModified = true;
    }
    return handled;
}

bool HandleGuestExceptionPortMessage(
        mach_msg_header_t *message, mach_msg_size_t sendSize,
        mach_msg_size_t receiveSize, mach_msg_bits_t requestBits,
        mach_msg_return_t *result) {
    if(!message || !result) return false;
    const bool thread = message->msgh_id >= 3613 && message->msgh_id <= 3615;
    const bool query = message->msgh_id == 3414 || message->msgh_id == 3614;
    if(!thread && !query && message->msgh_id != 3413 && message->msgh_id != 3415)
        return false;

    *result = MACH_MSG_SUCCESS;
    if(receiveSize < sizeof(mig_reply_error_t)) {
        message->msgh_size = sizeof(mig_reply_error_t);
        *result = MACH_RCV_TOO_LARGE;
        return true;
    }

    GuestThreadPortValidator isKnownThread = nullptr;
    GuestExceptionModeNotifier onBadAccessModeChanged = nullptr;
    {
        std::lock_guard<std::mutex> lock(gExceptionMutex);
        isKnownThread = gIsKnownThread;
        onBadAccessModeChanged = gOnBadAccessModeChanged;
    }

    const mach_port_t target = message->msgh_remote_port;
    bool valid = message->msgh_size == sendSize;
    bool monoForwarder = false;

    if(query) {
        ExceptionQuery32 request = {};
        valid &= sendSize == sizeof(ExceptionQuery32) &&
            !(requestBits & MACH_MSGH_BITS_COMPLEX);
        if(valid) {
            std::memcpy(&request, message, sizeof(request));
            valid = !std::memcmp(&request.ndr, &NDR_record, sizeof(NDR_record));
        }

        // thread_get_exception_ports (3614) when runtime hooks are active.
        if(thread && valid && isKnownThread != nullptr) {
            if(!MACH_PORT_VALID(target) || !isKnownThread(target)) {
                mig_reply_error_t reply = {};
                reply.Head = *message;
                reply.Head.msgh_bits &= ~MACH_MSGH_BITS_COMPLEX;
                reply.Head.msgh_size = sizeof(reply);
                reply.NDR = NDR_record;
                reply.RetCode = KERN_INVALID_ARGUMENT;
                std::memcpy(message, &reply, sizeof(reply));
                return true;
            }

            RegisteredExceptionPort entry = {};
            bool hasMatch = false;
            {
                std::lock_guard<std::mutex> lock(gExceptionMutex);
                auto it = gThreadBadAccessPorts.find(target);
                if(it != gThreadBadAccessPorts.end() &&
                        (it->second.mask & request.mask) != 0) {
                    entry = it->second;
                    hasMatch = true;
                }
            }
            if(hasMatch && MACH_PORT_VALID(entry.port)) {
                if(mach_port_mod_refs(mach_task_self(), entry.port,
                        MACH_PORT_RIGHT_SEND, 1) != KERN_SUCCESS) {
                    hasMatch = false;
                }
            }

            const mach_msg_type_number_t count = hasMatch ? 1 : 0;
            const mach_msg_size_t replySize = static_cast<mach_msg_size_t>(
                sizeof(ThreadGetExceptionPortsReply32) + count * 3 * sizeof(uint32_t));
            if(receiveSize < replySize) {
                if(hasMatch && MACH_PORT_VALID(entry.port)) {
                    (void)mach_port_deallocate(mach_task_self(), entry.port);
                }
                message->msgh_size = replySize;
                *result = MACH_RCV_TOO_LARGE;
                return true;
            }

            ThreadGetExceptionPortsReply32 reply = {};
            reply.Head = *message;
            reply.Head.msgh_bits |= MACH_MSGH_BITS_COMPLEX;
            reply.Head.msgh_size = replySize;
            reply.msgh_body.msgh_descriptor_count = 32;
            for(unsigned i = 0; i < 32; ++i) {
                reply.old_handlers[i].name = MACH_PORT_NULL;
                reply.old_handlers[i].disposition = MACH_MSG_TYPE_COPY_SEND;
                reply.old_handlers[i].type = MACH_MSG_PORT_DESCRIPTOR;
            }
            if(hasMatch) {
                reply.old_handlers[0].name = entry.port;
            }
            reply.NDR = NDR_record;
            reply.masksCnt = count;
            std::memcpy(message, &reply, sizeof(reply));
            if(hasMatch) {
                auto *tail = reinterpret_cast<uint32_t *>(
                    reinterpret_cast<unsigned char *>(message) + sizeof(reply));
                tail[0] = entry.mask;
                tail[1] = static_cast<uint32_t>(entry.behavior);
                tail[2] = static_cast<uint32_t>(entry.flavor);
            }
            return true;
        }
    } else {
        ExceptionPortRequest32 request = {};
        valid &= sendSize == sizeof(ExceptionPortRequest32) &&
            (requestBits & MACH_MSGH_BITS_COMPLEX);
        if(valid) {
            std::memcpy(&request, message, sizeof(request));
            valid = request.body.msgh_descriptor_count == 1 &&
                request.port.type == MACH_MSG_PORT_DESCRIPTOR &&
                request.port.disposition == MACH_MSG_TYPE_COPY_SEND &&
                !std::memcmp(&request.ndr, &NDR_record, sizeof(NDR_record));
            // Like the kernel, only a name that holds a send right can be
            // registered (guest port names are host names in this task).
            mach_port_type_t type = 0;
            const bool portHasSend = valid &&
                MACH_PORT_VALID(request.port.name) &&
                mach_port_type(mach_task_self(), request.port.name, &type) == KERN_SUCCESS &&
                (type & MACH_PORT_TYPE_SEND);
            monoForwarder = portHasSend && IsMonoSignalForwarderRegistration(request);

            // thread_set_exception_ports (3613) when runtime hooks are active.
            if(message->msgh_id == 3613 && valid && isKnownThread != nullptr) {
                kern_return_t retCode = KERN_NOT_SUPPORTED;
                mach_port_t oldPort = MACH_PORT_NULL;
                bool notifyMode = false;
                if(!MACH_PORT_VALID(target) || !isKnownThread(target)) {
                    retCode = KERN_INVALID_ARGUMENT;
                } else if(request.port.name == MACH_PORT_NULL) {
                    if((request.mask & EXC_MASK_BAD_ACCESS) != 0 &&
                            (request.mask & ~EXC_MASK_BAD_ACCESS) == 0) {
                        std::lock_guard<std::mutex> lock(gExceptionMutex);
                        auto it = gThreadBadAccessPorts.find(target);
                        if(it != gThreadBadAccessPorts.end()) {
                            oldPort = it->second.port;
                            gThreadBadAccessPorts.erase(it);
                            gRegisteredBadAccessCount.fetch_sub(
                                1, std::memory_order_release);
                            ReleasePassThroughPortLocked(oldPort);
                            notifyMode = true;
                        }
                        retCode = KERN_SUCCESS;
                    }
                } else if(portHasSend &&
                        request.mask == EXC_MASK_BAD_ACCESS &&
                        request.behavior == EXCEPTION_DEFAULT &&
                        IsSupportedThreadBadAccessFlavor(request.flavor)) {
                    if(mach_port_mod_refs(mach_task_self(), request.port.name,
                            MACH_PORT_RIGHT_SEND, 1) == KERN_SUCCESS) {
                        std::lock_guard<std::mutex> lock(gExceptionMutex);
                        auto it = gThreadBadAccessPorts.find(target);
                        if(it != gThreadBadAccessPorts.end()) {
                            oldPort = it->second.port;
                            ReleasePassThroughPortLocked(oldPort);
                            it->second = {
                                request.mask,
                                request.port.name,
                                request.behavior,
                                request.flavor,
                            };
                        } else {
                            gThreadBadAccessPorts.emplace(target, RegisteredExceptionPort{
                                request.mask,
                                request.port.name,
                                request.behavior,
                                request.flavor,
                            });
                            gRegisteredBadAccessCount.fetch_add(
                                1, std::memory_order_release);
                        }
                        RetainPassThroughPortLocked(request.port.name);
                        notifyMode = true;
                        retCode = KERN_SUCCESS;
                    } else {
                        retCode = KERN_INVALID_RIGHT;
                    }
                }
                if(MACH_PORT_VALID(oldPort)) {
                    (void)mach_port_deallocate(mach_task_self(), oldPort);
                }
                if(notifyMode && onBadAccessModeChanged != nullptr) {
                    // Serialize mode notifications and re-read authoritative state
                    // so concurrent registrations cannot deliver a stale toggle.
                    std::lock_guard<std::mutex> notifyLock(gModeNotifyMutex);
                    bool actualEnabled = false;
                    {
                        std::lock_guard<std::mutex> lock(gExceptionMutex);
                        actualEnabled = gThreadBadAccessPorts.find(target) !=
                            gThreadBadAccessPorts.end();
                    }
                    onBadAccessModeChanged(target, actualEnabled);
                }
                mig_reply_error_t reply = {};
                reply.Head = *message;
                reply.Head.msgh_bits &= ~MACH_MSGH_BITS_COMPLEX;
                reply.Head.msgh_size = sizeof(reply);
                reply.NDR = NDR_record;
                reply.RetCode = retCode;
                std::memcpy(message, &reply, sizeof(reply));
                return true;
            }
        }
    }

    mig_reply_error_t reply = {};
    reply.Head = *message;
    reply.Head.msgh_bits &= ~MACH_MSGH_BITS_COMPLEX;
    reply.Head.msgh_size = sizeof(reply);
    reply.NDR = NDR_record;
    reply.RetCode = !valid ? MIG_BAD_ARGUMENTS :
        (!MACH_PORT_VALID(target) ||
         (!thread && target != mach_task_self())) ? KERN_INVALID_ARGUMENT :
        monoForwarder ? KERN_SUCCESS : KERN_NOT_SUPPORTED;
    if(reply.RetCode == KERN_SUCCESS) {
        static std::atomic<bool> logged{false};
        if(!logged.exchange(true, std::memory_order_relaxed)) {
            printf("LC32: accepted Mono's task_set_exception_ports(EXC_MASK_BAD_ACCESS) "
                "forwarder without delivery (faults stay signals)\n");
        }
    }
    // Do not forward to task/thread_{set,swap}_exception_ports: an ARM32 crash
    // reporter cannot receive/interpret the emulator host's ARM64 exceptions.
    // A truthful failure lets optional reporters abandon registration instead
    // of aborting the game or claiming an exception handler was installed.
    std::memcpy(message, &reply, sizeof(reply));
    return true;
}
