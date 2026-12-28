#include <mach/clock.h>
#include <mach/mach.h>
#include <mach/mig_errors.h>
#include <mach/ndr.h>

#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>

/* Use raw iOS 10 requests so the libsystem_kernel trap fast paths cannot
 * bypass the RPC handlers under test. Only ports created here are mutated. */
struct __attribute__((packed, aligned(4))) request32 {
    mach_msg_header_t head;
    NDR_record_t ndr;
    uint32_t arguments[3];
};

struct rpc_buffer {
    union {
        struct request32 request;
        mig_reply_error_t reply;
        unsigned char bytes[640];
    } message;
    uint32_t canary[4];
};

_Static_assert(sizeof(struct request32) == 44, "ARM32 simple request layout");
_Static_assert(sizeof(mach_port_context_t) == 4, "ARM32 port context width");
static int failures;
static const mach_msg_size_t replyCapacity = 640;

static void report(const char *name, int passed) {
    printf("mach-simple-rpc-%s: %s\n", name, passed ? "PASS" : "FAIL");
    failures += !passed;
}

static void prepare(struct rpc_buffer *buffer, mach_port_t target,
        mach_msg_id_t id, unsigned count, uint32_t a, uint32_t b, uint32_t c) {
    memset(buffer, 0xa5, sizeof(*buffer));
    memset(&buffer->message.request, 0, sizeof(buffer->message.request));
    struct request32 *request = &buffer->message.request;
    request->head.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND,
        MACH_MSG_TYPE_MAKE_SEND_ONCE);
    request->head.msgh_remote_port = target;
    request->head.msgh_local_port = mig_get_reply_port();
    request->head.msgh_id = id;
    request->head.msgh_size = count ? 32 + 4 * count : 24;
    request->ndr = NDR_record;
    request->arguments[0] = a;
    request->arguments[1] = b;
    request->arguments[2] = c;
}

static mach_msg_return_t execute(struct rpc_buffer *buffer,
        mach_msg_size_t sendSize, mach_msg_size_t receiveSize) {
    unsigned char before[sizeof(*buffer)];
    memcpy(before, buffer, sizeof(before));
    mach_msg_return_t result = mach_msg(&buffer->message.request.head,
        MACH_SEND_MSG | MACH_RCV_MSG | MACH_RCV_TIMEOUT,
        sendSize, receiveSize, buffer->message.request.head.msgh_local_port,
        1000, MACH_PORT_NULL);
    if(memcmp((unsigned char *)buffer + receiveSize, before + receiveSize,
            sizeof(*buffer) - receiveSize)) {
        report("receive-capacity-canary", 0);
    }
    return result;
}

static int is_reply(const struct rpc_buffer *buffer, mach_msg_return_t result,
        mach_msg_id_t id, kern_return_t code, mach_msg_size_t size) {
    return result == MACH_MSG_SUCCESS &&
        buffer->message.reply.Head.msgh_id == id + 100 &&
        !(buffer->message.reply.Head.msgh_bits & MACH_MSGH_BITS_COMPLEX) &&
        buffer->message.reply.Head.msgh_size == size &&
        buffer->message.reply.RetCode == code &&
        memcmp(&buffer->message.reply.NDR, &NDR_record, sizeof(NDR_record)) == 0;
}

static uint32_t word(const struct rpc_buffer *buffer, size_t offset) {
    uint32_t value;
    memcpy(&value, buffer->message.bytes + offset, sizeof(value));
    return value;
}

static kern_return_t call_port(mach_msg_id_t id, unsigned count,
        uint32_t a, uint32_t b, uint32_t c, uint32_t *value) {
    struct rpc_buffer buffer;
    prepare(&buffer, mach_task_self(), id, count, a, b, c);
    mach_msg_return_t result = execute(&buffer,
        buffer.message.request.head.msgh_size, replyCapacity);
    kern_return_t code = buffer.message.reply.RetCode;
    mach_msg_size_t size = code == KERN_SUCCESS && value ? 40 : 36;
    if(!is_reply(&buffer, result, id, code, size)) return MIG_REPLY_MISMATCH;
    if(code == KERN_SUCCESS && value) *value = word(&buffer, 36);
    return code;
}

static void test_rename(mach_port_t receivePort) {
    mach_port_t secondPort = MACH_PORT_NULL;
    kern_return_t kr = call_port(3204, 1, MACH_PORT_RIGHT_RECEIVE,
        0, 0, &secondPort);
    report("rename-allocate-target", kr == KERN_SUCCESS &&
        MACH_PORT_VALID(secondPort));
    if(kr != KERN_SUCCESS) return;

    /* XNU 3789 already returns KERN_NOT_SUPPORTED unconditionally here.
     * Newer mach_port.defs removes the kernel RPC, returning MIG_BAD_ID.
     * Forward that precise native failure without mutating either owned port. */
    kr = call_port(3202, 2, receivePort, secondPort, 0, NULL);
    printf("mach-simple-rpc-rename-result: %d (0x%x)\n", kr, (unsigned)kr);
    report("rename-native-unavailable", kr == KERN_NOT_SUPPORTED ||
        kr == MIG_BAD_ID);
    uint32_t refs = 0;
    report("rename-source-intact", call_port(3207, 2, receivePort,
        MACH_PORT_RIGHT_RECEIVE, 0, &refs) == KERN_SUCCESS && refs == 1);
    refs = 0;
    report("rename-target-intact", call_port(3207, 2, secondPort,
        MACH_PORT_RIGHT_RECEIVE, 0, &refs) == KERN_SUCCESS && refs == 1);
    report("rename-destroy-target", call_port(3205, 1, secondPort,
        0, 0, NULL) == KERN_SUCCESS);
}

static kern_return_t get_context(mach_port_t port, uint64_t *context) {
    struct rpc_buffer buffer;
    prepare(&buffer, mach_task_self(), 3228, 1, port, 0, 0);
    mach_msg_return_t result = execute(&buffer, 36, replyCapacity);
    kern_return_t code = buffer.message.reply.RetCode;
    if(!is_reply(&buffer, result, 3228, code, code == KERN_SUCCESS ? 44 : 36))
        return MIG_REPLY_MISMATCH;
    if(code == KERN_SUCCESS)
        memcpy(context, buffer.message.bytes + 36, sizeof(*context));
    return code;
}

static void test_context(mach_port_t receivePort) {
    uint64_t context = UINT64_MAX;
    report("context-initial-zero", get_context(receivePort, &context) ==
        KERN_SUCCESS && context == 0);
    /* The public ARM32 wrapper narrows a 64-bit _kernelrpc wire value. */
    const uint64_t sentinel = UINT64_C(0x89abcdeff1234567);
    report("context-set-raw", call_port(3229, 3, receivePort,
        (uint32_t)sentinel, (uint32_t)(sentinel >> 32), NULL) == KERN_SUCCESS);
    context = 0;
    report("context-get-raw", get_context(receivePort, &context) ==
        KERN_SUCCESS && context == sentinel);
    struct {
        mach_port_context_t context;
        uint32_t canary;
    } output = {0, 0xa5a5a5a5U};
    kern_return_t kr = mach_port_get_context(mach_task_self(), receivePort,
        &output.context);
    report("context-public-get", kr == KERN_SUCCESS &&
        output.context == (uint32_t)sentinel && output.canary == 0xa5a5a5a5U);
    report("context-public-set", mach_port_set_context(mach_task_self(),
        receivePort, 0x89abcdefU) == KERN_SUCCESS);
    context = 0;
    report("context-public-roundtrip", get_context(receivePort, &context) ==
        KERN_SUCCESS && context == 0x89abcdefU);

    for(unsigned setter = 0; setter < 2; ++setter) {
        const mach_msg_id_t id = setter ? 3229 : 3228;
        const mach_msg_size_t size = setter ? 44 : 36;
        static const char *names[2][5] = {
            {"context-get-truncated", "context-get-extra", "context-get-ndr",
             "context-get-complex", "context-get-short-reply"},
            {"context-set-truncated", "context-set-extra", "context-set-ndr",
             "context-set-complex", "context-set-short-reply"}
        };
        for(unsigned variant = 0; variant < 5; ++variant) {
            struct rpc_buffer buffer;
            prepare(&buffer, mach_task_self(), id, setter ? 3 : 1,
                receivePort, 0x76543210U, 0);
            mach_msg_size_t sendSize = size, receiveSize = replyCapacity;
            switch(variant) {
                case 0: sendSize -= 4; break;
                case 1: sendSize += 4; break;
                case 2: buffer.message.request.ndr.int_rep ^= 1; break;
                case 3:
                    buffer.message.request.head.msgh_bits |= MACH_MSGH_BITS_COMPLEX;
                    break;
                case 4: receiveSize = setter ? 32 : 40; break;
            }
            mach_msg_return_t result = execute(&buffer, sendSize, receiveSize);
            int passed = variant == 4
                ? result == MACH_RCV_TOO_LARGE &&
                    buffer.message.reply.Head.msgh_size == (setter ? 36U : 44U)
                : is_reply(&buffer, result, id, MIG_BAD_ARGUMENTS, 36);
            context = 0;
            passed &= get_context(receivePort, &context) ==
                KERN_SUCCESS && context == 0x89abcdefU;
            report(names[setter][variant], passed);
        }
    }
    /* Error replies have no context payload and must not overwrite output. */
    context = sentinel;
    kr = get_context(MACH_PORT_NULL, &context);
    printf("mach-simple-rpc-context-invalid-get-result: %d\n", kr);
    report("context-get-invalid-name", kr == KERN_INVALID_RIGHT &&
        context == sentinel);
    kr = call_port(3229, 3, MACH_PORT_NULL, (uint32_t)sentinel,
        (uint32_t)(sentinel >> 32), NULL);
    printf("mach-simple-rpc-context-invalid-set-result: %d\n", kr);
    report("context-set-invalid-name", kr == KERN_INVALID_RIGHT);
    report("context-clear", mach_port_set_context(mach_task_self(), receivePort,
        0) == KERN_SUCCESS);
    context = sentinel;
    report("context-cleared", get_context(receivePort, &context) ==
        KERN_SUCCESS && context == 0);
}

static void test_validation(mach_port_t receivePort) {
    static const char *names[] = {"truncated-request", "extra-request-bytes",
        "stale-header-size", "complex-request", "unsupported-ndr",
        "short-mutation-receive", "valid-mod-refs"};
    for(unsigned variant = 0; variant < 7; ++variant) {
        struct rpc_buffer buffer;
        prepare(&buffer, mach_task_self(), 3208, 3,
            receivePort, MACH_PORT_RIGHT_SEND, 1);
        mach_msg_size_t sendSize = 44, receiveSize = replyCapacity;
        switch(variant) {
            case 0: sendSize = buffer.message.request.head.msgh_size = 40; break;
            case 1: sendSize = buffer.message.request.head.msgh_size = 48; break;
            case 2:
                /* The kernel replaces msgh_size with the trap's send size.
                 * MIG clients may leave that header field unset or stale. */
                buffer.message.request.head.msgh_size = 40;
                buffer.message.request.arguments[2] = 0;
                break;
            case 3:
                buffer.message.request.head.msgh_bits |= MACH_MSGH_BITS_COMPLEX;
                break;
            case 4: buffer.message.request.ndr.int_rep ^= 1; break;
            case 5: receiveSize = 24; break;
        }
        mach_msg_return_t result = execute(&buffer, sendSize, receiveSize);
        int passed = variant == 5
            ? result == MACH_RCV_TOO_LARGE &&
                buffer.message.reply.Head.msgh_size == 36
            : is_reply(&buffer, result, 3208,
                variant == 2 || variant == 6 ? KERN_SUCCESS : MIG_BAD_ARGUMENTS,
                36);
        uint32_t refs = 0;
        passed &= call_port(3207, 2, receivePort, MACH_PORT_RIGHT_SEND,
            0, &refs) == KERN_SUCCESS && refs == (variant == 6 ? 2U : 1U);
        report(names[variant], passed);
    }
    report("deallocate-send", call_port(3206, 1, receivePort, 0, 0, NULL) ==
        KERN_SUCCESS);
    uint32_t refs = 0;
    report("send-refcount-after-deallocate", call_port(3207, 2, receivePort,
        MACH_PORT_RIGHT_SEND, 0, &refs) == KERN_SUCCESS && refs == 1);
    report("negative-mod-refs", call_port(3208, 3, receivePort,
        MACH_PORT_RIGHT_SEND, (uint32_t)-1, NULL) == KERN_SUCCESS);
}

static void test_host_clock(void) {
    mach_port_t host = mach_host_self();
    struct rpc_buffer buffer;
    prepare(&buffer, host, 202, 0, 0, 0, 0);
    mach_msg_return_t result = execute(&buffer, 24, replyCapacity);
    report("guest-page-size", is_reply(&buffer, result, 202, KERN_SUCCESS, 40)
        && word(&buffer, 36) == 4096);

    vm_size_t pageSize = 0;
    kern_return_t kr = host_page_size(host, &pageSize);
    report("public-host-page-size", kr == KERN_SUCCESS && pageSize == 4096);
    pageSize = 0;
    kr = _host_page_size(host, &pageSize);
    report("public-host-page-size-rpc", kr == KERN_SUCCESS && pageSize == 4096);

    prepare(&buffer, host, 202, 0, 0, 0, 0);
    result = execute(&buffer, 24, 36);
    report("short-page-reply", result == MACH_RCV_TOO_LARGE &&
        buffer.message.reply.Head.msgh_size == 40);

    prepare(&buffer, host, 201, 0, 0, 0, 0);
    result = execute(&buffer, 24, replyCapacity);
    uint32_t count = word(&buffer, 40);
    int versionPassed = count > 1 && count <= 512 &&
        is_reply(&buffer, result, 201, KERN_SUCCESS, 44 + ((count + 3) & ~3U)) &&
        word(&buffer, 36) == 0 && buffer.message.bytes[44 + count - 1] == 0 &&
        memchr(buffer.message.bytes + 44, 0, count) ==
            buffer.message.bytes + 44 + count - 1;
    report("kernel-version-wire-string", versionPassed);

    kernel_version_t publicVersion;
    memset(publicVersion, 0xa5, sizeof(publicVersion));
    kr = host_kernel_version(host, publicVersion);
    const size_t publicVersionLength = strnlen(publicVersion,
        sizeof(publicVersion));
    report("public-host-kernel-version", kr == KERN_SUCCESS && versionPassed &&
        publicVersionLength + 1 == count &&
        memcmp(publicVersion, buffer.message.bytes + 44, count) == 0);

    clock_serv_t clock = MACH_PORT_NULL;
    kr = host_get_clock_service(host, SYSTEM_CLOCK, &clock);
    report("clock-service", kr == KERN_SUCCESS && MACH_PORT_VALID(clock));
    if(kr == KERN_SUCCESS) {
        integer_t attribute = 0;
        mach_msg_type_number_t attributeCount = 1;
        kr = clock_get_attributes(clock, CLOCK_GET_TIME_RES, &attribute,
            &attributeCount);
        report("public-clock-get-attributes", kr == KERN_SUCCESS &&
            attributeCount == 1 && attribute > 0);
        for(unsigned variant = 0; variant < 4; ++variant) {
            prepare(&buffer, clock, 1001, 2, CLOCK_GET_TIME_RES,
                variant == 1 ? 2 : 1, 0);
            if(variant == 2) buffer.message.request.arguments[0] = 0x7fffffff;
            result = execute(&buffer, 40, variant == 3 ? 40 : replyCapacity);
            int passed;
            if(variant == 0) {
                passed = is_reply(&buffer, result, 1001, KERN_SUCCESS, 44) &&
                    word(&buffer, 36) == 1 && word(&buffer, 40) > 0;
            } else if(variant == 1) {
                passed = is_reply(&buffer, result, 1001, MIG_ARRAY_TOO_LARGE, 36);
            } else if(variant == 2) {
                passed = buffer.message.reply.RetCode != KERN_SUCCESS &&
                    is_reply(&buffer, result, 1001,
                        buffer.message.reply.RetCode, 36);
            } else {
                passed = result == MACH_RCV_TOO_LARGE &&
                    buffer.message.reply.Head.msgh_size == 44;
            }
            static const char *names[] = {"clock-resolution", "clock-large-count",
                "clock-invalid-flavor", "clock-short-reply"};
            report(names[variant], passed);
        }
        mach_port_deallocate(mach_task_self(), clock);
    }
    mach_port_deallocate(mach_task_self(), host);
}

static void test_exception_ports(void) {
    report("registered-ports-isolated", mach_ports_register(
        mach_task_self(), NULL, 0) == KERN_NOT_SUPPORTED);
    /* Guest crash reporters must not install ARM32 exception handlers on the
     * native ARM64 host task. The public MIG stubs must receive a real error,
     * without consuming the reporter's own port or writing output arrays. */
    mach_port_t port = MACH_PORT_NULL;
    kern_return_t kr = mach_port_allocate(mach_task_self(),
        MACH_PORT_RIGHT_RECEIVE, &port);
    report("exception-allocate", kr == KERN_SUCCESS);
    if(kr != KERN_SUCCESS) return;
    kr = mach_port_insert_right(mach_task_self(), port, port,
        MACH_MSG_TYPE_MAKE_SEND);
    report("exception-send-right", kr == KERN_SUCCESS);
    if(kr == KERN_SUCCESS) {
        exception_mask_t masks[EXC_TYPES_COUNT];
        exception_handler_t ports[EXC_TYPES_COUNT];
        exception_behavior_t behaviors[EXC_TYPES_COUNT];
        thread_state_flavor_t flavors[EXC_TYPES_COUNT];
        for(unsigned swap = 0; swap < 2; ++swap) {
            memset(masks, 0xa5, sizeof(masks));
            memset(ports, 0xa5, sizeof(ports));
            memset(behaviors, 0xa5, sizeof(behaviors));
            memset(flavors, 0xa5, sizeof(flavors));
            mach_msg_type_number_t count = EXC_TYPES_COUNT;
            kr = swap ? task_swap_exception_ports(mach_task_self(),
                EXC_MASK_BAD_ACCESS, port, EXCEPTION_DEFAULT, ARM_THREAD_STATE,
                masks, &count, ports, behaviors, flavors) :
                task_get_exception_ports(mach_task_self(), EXC_MASK_BAD_ACCESS,
                masks, &count, ports, behaviors, flavors);
            int intact = count == EXC_TYPES_COUNT;
            for(unsigned i = 0; i < EXC_TYPES_COUNT; ++i) {
                intact &= (uint32_t)masks[i] == 0xa5a5a5a5U &&
                    (uint32_t)ports[i] == 0xa5a5a5a5U &&
                    (uint32_t)behaviors[i] == 0xa5a5a5a5U &&
                    (uint32_t)flavors[i] == 0xa5a5a5a5U;
            }
            report(swap ? "exception-swap-unsupported" : "exception-get-unsupported",
                kr == KERN_NOT_SUPPORTED && intact);
        }
        report("exception-set-unsupported", task_set_exception_ports(
            mach_task_self(), EXC_MASK_BAD_ACCESS | EXC_MASK_BAD_INSTRUCTION,
            port, EXCEPTION_DEFAULT, ARM_THREAD_STATE) == KERN_NOT_SUPPORTED);
        /* Mono's signal forwarder (mini-darwin.c) asserts this exact
         * registration succeeds; it is accepted but never delivered to. */
        report("exception-set-mono-forwarder", task_set_exception_ports(
            mach_task_self(), EXC_MASK_BAD_ACCESS, port, EXCEPTION_DEFAULT,
            ARM_THREAD_STATE) == KERN_SUCCESS);
        thread_t thread = mach_thread_self();
        mach_msg_type_number_t count = EXC_TYPES_COUNT;
        report("thread-exception-get-initial-empty", thread_get_exception_ports(
            thread, EXC_MASK_BAD_ACCESS, masks, &count, ports, behaviors, flavors)
            == KERN_SUCCESS && count == 0);
        report("thread-exception-set-wider-unsupported", thread_set_exception_ports(
            thread, EXC_MASK_BAD_ACCESS | EXC_MASK_BAD_INSTRUCTION, port,
            EXCEPTION_DEFAULT, ARM_THREAD_STATE) == KERN_NOT_SUPPORTED);
        report("thread-exception-set-bad-access", thread_set_exception_ports(
            thread, EXC_MASK_BAD_ACCESS, port, EXCEPTION_DEFAULT, ARM_THREAD_STATE)
            == KERN_SUCCESS);
        count = EXC_TYPES_COUNT;
        kr = thread_get_exception_ports(thread, EXC_MASK_BAD_ACCESS,
            masks, &count, ports, behaviors, flavors);
        report("thread-exception-get-roundtrip", kr == KERN_SUCCESS && count == 1 &&
            masks[0] == EXC_MASK_BAD_ACCESS && ports[0] == port &&
            behaviors[0] == EXCEPTION_DEFAULT && flavors[0] == ARM_THREAD_STATE);
        if(kr == KERN_SUCCESS && count == 1 && MACH_PORT_VALID(ports[0])) {
            mach_port_deallocate(mach_task_self(), ports[0]);
        }
        report("thread-exception-swap-unsupported", thread_swap_exception_ports(
            thread, EXC_MASK_BAD_ACCESS, port, EXCEPTION_DEFAULT, ARM_THREAD_STATE,
            masks, &count, ports, behaviors, flavors) == KERN_NOT_SUPPORTED);
        report("thread-exception-clear", thread_set_exception_ports(
            thread, EXC_MASK_BAD_ACCESS, MACH_PORT_NULL, 0, 0) == KERN_SUCCESS);
        count = EXC_TYPES_COUNT;
        report("thread-exception-get-cleared", thread_get_exception_ports(
            thread, EXC_MASK_BAD_ACCESS, masks, &count, ports, behaviors, flavors)
            == KERN_SUCCESS && count == 0);
        mach_port_deallocate(mach_task_self(), thread);
        mach_port_urefs_t refs = 0;
        report("exception-send-right-intact", mach_port_get_refs(mach_task_self(),
            port, MACH_PORT_RIGHT_SEND, &refs) == KERN_SUCCESS && refs == 1);
        mach_port_deallocate(mach_task_self(), port);
    }
    mach_port_mod_refs(mach_task_self(), port, MACH_PORT_RIGHT_RECEIVE, -1);
}

struct bad_access_server_ctx {
    mach_port_t port;
    thread_t target_thread;
    uintptr_t guard_addr;
    uint32_t *redirect_slot;
    int saw_exception;
    int saw_far_match;
    int set_state_ok;
};

static void *bad_access_server_main(void *arg) {
    struct bad_access_server_ctx *ctx = (struct bad_access_server_ctx *)arg;
    struct __attribute__((packed, aligned(4))) {
        mach_msg_header_t head;
        mach_msg_body_t body;
        mach_msg_port_descriptor_t thread;
        mach_msg_port_descriptor_t task;
        NDR_record_t ndr;
        exception_type_t exception;
        mach_msg_type_number_t codeCnt;
        int32_t code[2];
        mach_msg_trailer_t trailer;
    } req;
    memset(&req, 0, sizeof(req));
    kern_return_t mr = mach_msg(&req.head,
        MACH_RCV_MSG | MACH_RCV_LARGE | MACH_RCV_TIMEOUT,
        0, sizeof(req), ctx->port, 5000, MACH_PORT_NULL);
    if(mr != MACH_MSG_SUCCESS) return NULL;
    if(req.head.msgh_id == 2401 &&
       (req.head.msgh_bits & MACH_MSGH_BITS_COMPLEX) != 0 &&
       req.body.msgh_descriptor_count == 2 &&
       req.thread.name == ctx->target_thread &&
       req.task.name == mach_task_self() &&
       req.exception == EXC_BAD_ACCESS &&
       req.codeCnt == 2 && req.code[0] == KERN_PROTECTION_FAILURE &&
       (uint32_t)req.code[1] == (uint32_t)ctx->guard_addr) {
        ctx->saw_exception = 1;
    }
    arm_exception_state_t exc;
    mach_msg_type_number_t exc_cnt = ARM_EXCEPTION_STATE_COUNT;
    if(thread_get_state(req.thread.name, ARM_EXCEPTION_STATE,
            (thread_state_t)&exc, &exc_cnt) == KERN_SUCCESS &&
       exc_cnt == ARM_EXCEPTION_STATE_COUNT &&
       exc.__far == (uint32_t)ctx->guard_addr) {
        ctx->saw_far_match = 1;
    }
    arm_thread_state_t ts;
    mach_msg_type_number_t ts_cnt = ARM_THREAD_STATE_COUNT;
    kern_return_t reply_code = KERN_FAILURE;
    if(ctx->saw_exception && ctx->saw_far_match &&
       thread_get_state(req.thread.name, ARM_THREAD_STATE,
            (thread_state_t)&ts, &ts_cnt) == KERN_SUCCESS &&
       ts_cnt == ARM_THREAD_STATE_COUNT) {
        /* Redirect whichever register holds guard_addr to redirect_slot. */
        for(unsigned i = 0; i < 13; ++i) {
            if(ts.__r[i] == (uint32_t)ctx->guard_addr) {
                ts.__r[i] = (uint32_t)(uintptr_t)ctx->redirect_slot;
            }
        }
        if(thread_set_state(req.thread.name, ARM_THREAD_STATE,
                (thread_state_t)&ts, ts_cnt) == KERN_SUCCESS) {
            ctx->set_state_ok = 1;
            reply_code = KERN_SUCCESS;
        }
    }
    mig_reply_error_t rep;
    memset(&rep, 0, sizeof(rep));
    rep.Head.msgh_bits = MACH_MSGH_BITS(MACH_MSGH_BITS_REMOTE(req.head.msgh_bits), 0);
    rep.Head.msgh_size = sizeof(rep);
    rep.Head.msgh_remote_port = req.head.msgh_remote_port;
    rep.Head.msgh_local_port = MACH_PORT_NULL;
    rep.Head.msgh_id = req.head.msgh_id + 100;
    rep.NDR = NDR_record;
    rep.RetCode = reply_code;
    (void)mach_msg(&rep.Head, MACH_SEND_MSG, sizeof(rep), 0,
        MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
    if(MACH_PORT_VALID(req.thread.name)) {
        (void)mach_port_deallocate(mach_task_self(), req.thread.name);
    }
    if(MACH_PORT_VALID(req.task.name)) {
        (void)mach_port_deallocate(mach_task_self(), req.task.name);
    }
    return NULL;
}

__attribute__((noinline))
static uint32_t read_faulting_word(volatile uint32_t *ptr) {
    return *ptr;
}

static void test_bad_access_delivery(void) {
    void *page = mmap(NULL, 4096, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
    report("bad-access-mmap-prot-none", page != MAP_FAILED);
    if(page == MAP_FAILED) return;

    mach_port_t port = MACH_PORT_NULL;
    kern_return_t kr = mach_port_allocate(mach_task_self(),
        MACH_PORT_RIGHT_RECEIVE, &port);
    if(kr == KERN_SUCCESS) {
        kr = mach_port_insert_right(mach_task_self(), port, port,
            MACH_MSG_TYPE_MAKE_SEND);
    }
    report("bad-access-port", kr == KERN_SUCCESS);
    if(kr != KERN_SUCCESS) {
        munmap(page, 4096);
        return;
    }

    uint32_t redirect_value = 0x5A17C0DEu;
    thread_t self = mach_thread_self();
    struct bad_access_server_ctx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.port = port;
    ctx.target_thread = self;
    ctx.guard_addr = (uintptr_t)page + 0x1f8;
    ctx.redirect_slot = &redirect_value;

    pthread_t server = 0;
    int pcr = pthread_create(&server, NULL, bad_access_server_main, &ctx);
    report("bad-access-server-thread", pcr == 0);
    if(pcr == 0) {
        kr = thread_set_exception_ports(self, EXC_MASK_BAD_ACCESS, port,
            EXCEPTION_DEFAULT, ARM_THREAD_STATE);
        report("bad-access-install-port", kr == KERN_SUCCESS);
        uint32_t got = 0;
        if(kr == KERN_SUCCESS) {
            got = read_faulting_word((volatile uint32_t *)ctx.guard_addr);
        }
        pthread_join(server, NULL);
        (void)thread_set_exception_ports(self, EXC_MASK_BAD_ACCESS,
            MACH_PORT_NULL, 0, 0);
        report("bad-access-saw-exception", ctx.saw_exception == 1);
        report("bad-access-saw-far", ctx.saw_far_match == 1);
        report("bad-access-set-state", ctx.set_state_ok == 1);
        report("bad-access-recovered-value", got == redirect_value);
    }
    mach_port_deallocate(mach_task_self(), self);
    mach_port_deallocate(mach_task_self(), port);
    mach_port_mod_refs(mach_task_self(), port, MACH_PORT_RIGHT_RECEIVE, -1);
    munmap(page, 4096);
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    test_host_clock();
    test_exception_ports();
    test_bad_access_delivery();
    mach_port_t receivePort = MACH_PORT_NULL, portSet = MACH_PORT_NULL;
    kern_return_t kr = call_port(3204, 1, MACH_PORT_RIGHT_RECEIVE,
        0, 0, &receivePort);
    report("allocate-receive", kr == KERN_SUCCESS && MACH_PORT_VALID(receivePort));
    if(kr != KERN_SUCCESS) return 1;
    uint32_t refs = 0;
    report("receive-refs", call_port(3207, 2, receivePort, MACH_PORT_RIGHT_RECEIVE,
        0, &refs) == KERN_SUCCESS && refs == 1);
    report("allocate-name-collision", call_port(3203, 2, MACH_PORT_RIGHT_RECEIVE,
        receivePort, 0, NULL) == KERN_NAME_EXISTS);
    test_rename(receivePort);
    test_context(receivePort);
    report("set-mscount", call_port(3210, 2, receivePort, 7, 0, NULL) == KERN_SUCCESS);
    report("set-seqno", call_port(3216, 2, receivePort, 41, 0, NULL) == KERN_SUCCESS);
    mach_port_status_t status = {0};
    mach_msg_type_number_t statusCount = MACH_PORT_RECEIVE_STATUS_COUNT;
    kr = mach_port_get_attributes(mach_task_self(), receivePort,
        MACH_PORT_RECEIVE_STATUS, (mach_port_info_t)&status, &statusCount);
    report("receive-status", kr == KERN_SUCCESS && status.mps_mscount == 7 &&
        status.mps_seqno == 41);
    kr = call_port(3204, 1, MACH_PORT_RIGHT_PORT_SET, 0, 0, &portSet);
    report("allocate-port-set", kr == KERN_SUCCESS && MACH_PORT_VALID(portSet));
    if(kr == KERN_SUCCESS) {
        report("move-member", call_port(3212, 2, receivePort, portSet, 0, NULL) ==
            KERN_SUCCESS);
        report("extract-member", call_port(3227, 2, receivePort, portSet, 0, NULL) ==
            KERN_SUCCESS);
        report("insert-member", call_port(3226, 2, receivePort, portSet, 0, NULL) ==
            KERN_SUCCESS);
        report("remove-memberships", call_port(3212, 2, receivePort,
            MACH_PORT_NULL, 0, NULL) == KERN_SUCCESS);
    }
    kr = mach_port_insert_right(mach_task_self(), receivePort,
        receivePort, MACH_MSG_TYPE_MAKE_SEND);
    report("create-send-right", kr == KERN_SUCCESS);
    if(kr == KERN_SUCCESS) test_validation(receivePort);
    report("destroy-receive", call_port(3205, 1, receivePort, 0, 0, NULL) ==
        KERN_SUCCESS);
    if(MACH_PORT_VALID(portSet)) {
        report("destroy-port-set", call_port(3205, 1, portSet, 0, 0, NULL) ==
            KERN_SUCCESS);
    }
    printf("mach-simple-rpc-regression: %s\n", failures ? "FAIL" : "PASS");
    return failures != 0;
}
