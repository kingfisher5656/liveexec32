#include "jit_launch.h"
#include "jit_translations.h"
#include "lc32_profile.h"
#include <stdio.h>
#include <TargetConditionals.h>
#include "LC32DebugLog.h"
#include <unistd.h>
#include <stdlib.h>
#include <fcntl.h>
#include <errno.h>
#include <sys/types.h>
#include <sys/stat.h>
#include <time.h>
#include <assert.h>
#include <signal.h>
#include <libgen.h>

#include <copyfile.h>
#include <dlfcn.h>
#include <dirent.h>
#include <libkern/OSByteOrder.h>
#include <sys/mman.h>
#include <sys/clonefile.h>
#include <mach/arm/thread_status.h>
#include <mach-o/fat.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach-o/reloc.h>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <sys/syscall.h>

#include <string.h>
#include <ctype.h>
#include <string>
#include <utility>
#include <vector>
#include "LiveExec32Shared.h"
#include "dynarmic.h"
#include "arm_dynarmic_cp15.h"
#include "debugger_server.h"
#include "guest_bootstrap.h"
#include <CoreFoundation/CoreFoundation.h>
#include "../../include/LC32BuiltinGameSettings.h"

extern "C" void LC32ConfigureLegacyAppTransportSecurity(
    uint32_t guestSDKVersion);
extern "C" void LC32MountFoundationTemporaryDirectory();

static uint32_t guestExecutableSDKVersion;

extern "C" uint32_t LC32GetGuestExecutableSDKVersion(void) {
    return guestExecutableSDKVersion;
}

static void InstallGuestTracepointsFromEnvironment() {
    const char *value = getenv("LC32_GUEST_TRACEPOINTS");
    if (value == nullptr || value[0] == '\0') {
        return;
    }

    char *list = strdup(value);
    if (list == nullptr) {
        fprintf(stderr,
            "LC32: could not allocate guest tracepoint list\n");
        return;
    }
    char *state = nullptr;
    for (char *token = strtok_r(list, ", \t\r\n", &state);
         token != nullptr;
         token = strtok_r(nullptr, ", \t\r\n", &state)) {
        errno = 0;
        char *end = nullptr;
        const unsigned long long parsed =
            strtoull(token, &end, 0);
        if (errno != 0 || end == token || *end != '\0' ||
                parsed > UINT32_MAX ||
                !Dynarmic_guest_tracepoint_set(parsed)) {
            fprintf(stderr,
                "LC32: failed to install guest tracepoint '%s'\n",
                token);
            continue;
        }
        fprintf(stderr,
            "LC32: installed one-shot guest tracepoint at 0x%08x\n",
            static_cast<uint32_t>(parsed) & ~1u);
    }
    free(list);
}

namespace {

constexpr uint32_t LC32MaximumFatSlices = 32;
constexpr uint32_t LC32MaximumLoadCommands = 65536;
constexpr uint32_t LC32EmbeddedSignatureMagic = 0xfade0cc0;

struct LC32MappedMachO {
    uintptr_t address = 0;
    size_t size = 0;
};

uint32_t LC32ConvertUInt32(uint32_t value, bool swap) {
    return swap ? OSSwapInt32(value) : value;
}

uint64_t LC32ConvertUInt64(uint64_t value, bool swap) {
    return swap ? OSSwapInt64(value) : value;
}

uint32_t LC32BaseCPUSubtype(cpu_subtype_t subtype) {
    return static_cast<uint32_t>(subtype) &
        ~static_cast<uint32_t>(CPU_SUBTYPE_MASK);
}

bool LC32RangeFits(uint64_t offset, uint64_t size, uint64_t containerSize) {
    return offset <= containerSize && size <= containerSize - offset;
}

bool LC32ReadEmbeddedSignatureLength(
        const uint8_t *imageBytes, size_t imageSize,
        const linkedit_data_command &command,
        uint32_t *signatureLength) {
    if(imageBytes == nullptr || signatureLength == nullptr ||
            command.datasize < sizeof(uint32_t) * 3 ||
            !LC32RangeFits(command.dataoff,
                command.datasize, imageSize)) {
        return false;
    }

    const uint8_t *signature = imageBytes + command.dataoff;
    uint32_t magic = 0;
    uint32_t length = 0;
    uint32_t count = 0;
    memcpy(&magic, signature, sizeof(magic));
    memcpy(&length, signature + sizeof(uint32_t), sizeof(length));
    memcpy(&count, signature + sizeof(uint32_t) * 2, sizeof(count));
    magic = OSSwapBigToHostInt32(magic);
    length = OSSwapBigToHostInt32(length);
    count = OSSwapBigToHostInt32(count);

    const uint64_t indexBytes =
        sizeof(uint32_t) * 3 + static_cast<uint64_t>(count) * 8;
    if(magic != LC32EmbeddedSignatureMagic ||
            length < indexBytes || length > command.datasize) {
        return false;
    }
    *signatureLength = length;
    return true;
}

bool LC32RoundUpGuestPage(uint32_t size, uint32_t *roundedSize) {
    if(roundedSize == nullptr) return false;
    const uint64_t rounded =
        (static_cast<uint64_t>(size) + DYN_PAGE_MASK) &
        ~static_cast<uint64_t>(DYN_PAGE_MASK);
    if(rounded > UINT32_MAX) return false;
    *roundedSize = static_cast<uint32_t>(rounded);
    return true;
}

bool LC32ReadSegmentCommand(
        const uint8_t *commandBytes, uint32_t commandSize,
        size_t imageSize, segment_command *result,
        uint32_t *roundedFileSize) {
    if(commandBytes == nullptr ||
            commandSize < sizeof(segment_command)) {
        return false;
    }

    segment_command segment = {};
    memcpy(&segment, commandBytes, sizeof(segment));
    const uint64_t sectionBytes =
        static_cast<uint64_t>(segment.nsects) *
        sizeof(struct section);
    if(!LC32RangeFits(sizeof(segment_command),
            sectionBytes, commandSize) ||
            !LC32RangeFits(segment.fileoff,
                segment.filesize, imageSize) ||
            (segment.vmaddr & DYN_PAGE_MASK) != 0) {
        return false;
    }
    /*
     * Old ld64 (Xcode 4.x era, e.g. Dungeon Defenders' UDKGame) leaves the
     * final __LINKEDIT vmsize unaligned (0x4a27a0).  Real dyld rounds every
     * segment's vmsize up to a page, so do the same instead of rejecting.
     */
    uint32_t roundedVMSize = 0;
    if(segment.filesize > segment.vmsize ||
            !LC32RoundUpGuestPage(segment.vmsize, &roundedVMSize) ||
            !LC32RangeFits(segment.vmaddr, roundedVMSize,
                UINT64_C(1) << 32)) {
        return false;
    }
    segment.vmsize = roundedVMSize;

    uint32_t rounded = 0;
    if(!LC32RoundUpGuestPage(segment.filesize, &rounded) ||
            rounded > segment.vmsize) {
        return false;
    }
    if(result != nullptr) *result = segment;
    if(roundedFileSize != nullptr) *roundedFileSize = rounded;
    return true;
}

bool LC32ReadARMThreadState(
        const uint8_t *commandBytes, uint32_t commandSize,
        arm_thread_state_t *result) {
    if(commandBytes == nullptr ||
            commandSize < sizeof(thread_command)) {
        return false;
    }

    uint64_t payloadOffset = sizeof(thread_command);
    bool foundState = false;
    arm_thread_state_t state = {};
    while(payloadOffset < commandSize) {
        if(!LC32RangeFits(payloadOffset,
                sizeof(uint32_t) * 2, commandSize)) {
            return false;
        }

        uint32_t flavor = 0;
        uint32_t count = 0;
        memcpy(&flavor, commandBytes + payloadOffset,
            sizeof(flavor));
        memcpy(&count,
            commandBytes + payloadOffset + sizeof(flavor),
            sizeof(count));
        payloadOffset += sizeof(uint32_t) * 2;

        const uint64_t stateSize =
            static_cast<uint64_t>(count) * sizeof(uint32_t);
        if(!LC32RangeFits(payloadOffset,
                stateSize, commandSize)) {
            return false;
        }

        if(flavor == ARM_THREAD_STATE ||
                flavor == ARM_THREAD_STATE32) {
            if(foundState ||
                    count != ARM_THREAD_STATE_COUNT ||
                    stateSize != sizeof(state)) {
                return false;
            }
            memcpy(&state, commandBytes + payloadOffset,
                sizeof(state));
            foundState = true;
        }
        payloadOffset += stateSize;
    }

    if(!foundState || payloadOffset != commandSize) return false;
    if(result != nullptr) *result = state;
    return true;
}

bool LC32ValidateARMImage(
        const uint8_t *fileBytes, size_t fileSize,
        uint64_t offset, uint64_t size,
        cpu_subtype_t descriptorSubtype) {
    if(!LC32RangeFits(offset, size, fileSize) ||
            size < sizeof(mach_header)) {
        return false;
    }

    mach_header header = {};
    memcpy(&header, fileBytes + offset, sizeof(header));
    if(header.magic != MH_MAGIC || header.cputype != CPU_TYPE_ARM ||
            LC32BaseCPUSubtype(header.cpusubtype) !=
                LC32BaseCPUSubtype(descriptorSubtype) ||
            header.ncmds > LC32MaximumLoadCommands ||
            header.ncmds > header.sizeofcmds / sizeof(load_command) ||
            header.sizeofcmds > size - sizeof(header)) {
        return false;
    }

    uint64_t commandOffset = sizeof(header);
    const uint64_t commandsEnd = commandOffset + header.sizeofcmds;
    for(uint32_t index = 0; index < header.ncmds; index++) {
        if(!LC32RangeFits(
                commandOffset, sizeof(load_command), commandsEnd)) {
            return false;
        }
        load_command command = {};
        memcpy(&command, fileBytes + offset + commandOffset,
            sizeof(command));
        if(command.cmdsize < sizeof(command) ||
                (command.cmdsize % sizeof(uint32_t)) != 0 ||
                !LC32RangeFits(
                    commandOffset, command.cmdsize, commandsEnd)) {
            return false;
        }
        const uint8_t *commandBytes =
            fileBytes + offset + commandOffset;
        if(command.cmd == LC_SEGMENT) {
            if(!LC32ReadSegmentCommand(commandBytes,
                    command.cmdsize, size, nullptr, nullptr)) {
                return false;
            }
        } else if(command.cmd == LC_UNIXTHREAD) {
            if(!LC32ReadARMThreadState(commandBytes,
                    command.cmdsize, nullptr)) {
                return false;
            }
        } else if(command.cmd == LC_ENCRYPTION_INFO ||
                command.cmd == LC_ENCRYPTION_INFO_64) {
            const size_t encryptionCommandSize =
                command.cmd == LC_ENCRYPTION_INFO_64 ?
                    sizeof(encryption_info_command_64) :
                    sizeof(encryption_info_command);
            if(command.cmdsize < encryptionCommandSize) return false;
        } else if(command.cmd == LC_CODE_SIGNATURE) {
            if(command.cmdsize < sizeof(linkedit_data_command)) {
                return false;
            }
            linkedit_data_command signature = {};
            memcpy(&signature, commandBytes, sizeof(signature));
            if(!LC32RangeFits(signature.dataoff,
                    signature.datasize, size)) {
                return false;
            }
        }
        commandOffset += command.cmdsize;
    }
    return commandOffset == commandsEnd;
}

int LC32ARMSubtypePriority(cpu_subtype_t subtype) {
    switch(LC32BaseCPUSubtype(subtype)) {
        case CPU_SUBTYPE_ARM_V7S:
            return 5;
        case CPU_SUBTYPE_ARM_V7:
            return 4;
        case CPU_SUBTYPE_ARM_V6:
            return 3;
        case CPU_SUBTYPE_ARM_ALL:
            return 2;
        default:
            return 1;
    }
}

bool LC32SelectARMImage(
        const uint8_t *fileBytes, size_t fileSize,
        LC32MappedMachO *selection) {
    if(fileSize < sizeof(uint32_t) || selection == nullptr) return false;

    uint32_t magic = 0;
    memcpy(&magic, fileBytes, sizeof(magic));
    if(magic == MH_MAGIC) {
        mach_header header = {};
        if(fileSize < sizeof(header)) return false;
        memcpy(&header, fileBytes, sizeof(header));
        if(!LC32ValidateARMImage(
                fileBytes, fileSize, 0, fileSize, header.cpusubtype)) {
            return false;
        }
        selection->address = reinterpret_cast<uintptr_t>(fileBytes);
        selection->size = fileSize;
        return true;
    }

    const bool fat64 = magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64;
    const bool fat32 = magic == FAT_MAGIC || magic == FAT_CIGAM;
    if(!fat32 && !fat64) return false;
    const bool swap = magic == FAT_CIGAM || magic == FAT_CIGAM_64;
    if(fileSize < sizeof(fat_header)) return false;

    fat_header header = {};
    memcpy(&header, fileBytes, sizeof(header));
    const uint32_t count = LC32ConvertUInt32(header.nfat_arch, swap);
    const size_t entrySize = fat64 ?
        sizeof(fat_arch_64) : sizeof(fat_arch);
    const uint64_t tableSize = sizeof(header) +
        static_cast<uint64_t>(count) * entrySize;
    if(count == 0 || count > LC32MaximumFatSlices ||
            tableSize > fileSize) {
        return false;
    }

    int selectedPriority = 0;
    for(uint32_t index = 0; index < count; index++) {
        const uint64_t entryOffset = sizeof(header) +
            static_cast<uint64_t>(index) * entrySize;
        cpu_type_t cpuType = 0;
        cpu_subtype_t cpuSubtype = 0;
        uint64_t sliceOffset = 0;
        uint64_t sliceSize = 0;
        if(fat64) {
            fat_arch_64 architecture = {};
            memcpy(&architecture, fileBytes + entryOffset,
                sizeof(architecture));
            cpuType = static_cast<cpu_type_t>(LC32ConvertUInt32(
                static_cast<uint32_t>(architecture.cputype), swap));
            cpuSubtype = static_cast<cpu_subtype_t>(LC32ConvertUInt32(
                static_cast<uint32_t>(architecture.cpusubtype), swap));
            sliceOffset = LC32ConvertUInt64(architecture.offset, swap);
            sliceSize = LC32ConvertUInt64(architecture.size, swap);
        } else {
            fat_arch architecture = {};
            memcpy(&architecture, fileBytes + entryOffset,
                sizeof(architecture));
            cpuType = static_cast<cpu_type_t>(LC32ConvertUInt32(
                static_cast<uint32_t>(architecture.cputype), swap));
            cpuSubtype = static_cast<cpu_subtype_t>(LC32ConvertUInt32(
                static_cast<uint32_t>(architecture.cpusubtype), swap));
            sliceOffset = LC32ConvertUInt32(architecture.offset, swap);
            sliceSize = LC32ConvertUInt32(architecture.size, swap);
        }

        if(!LC32RangeFits(sliceOffset, sliceSize, fileSize)) return false;
        if(cpuType != CPU_TYPE_ARM) continue;
        if(!LC32ValidateARMImage(fileBytes, fileSize,
                sliceOffset, sliceSize, cpuSubtype)) {
            return false;
        }

        const int priority = LC32ARMSubtypePriority(cpuSubtype);
        if(priority > selectedPriority) {
            selection->address = reinterpret_cast<uintptr_t>(
                fileBytes + sliceOffset);
            selection->size = static_cast<size_t>(sliceSize);
            selectedPriority = priority;
        }
    }
    return selection->address != 0;
}

[[noreturn]] void LC32MapFileFailure(
        const char *path, const char *message) {
    fprintf(stderr, "LC32: could not map %s: %s\n",
        path ? path : "(null)", message);
    // Join any in-flight background snapshot reader before exit(1) skips stack
    // destructors and runs static destructors.
    LC32Translations::FinishStartup();
    exit(1);
}

} // anonymous namespace

namespace {

struct DeferredSealRange {
    u32 address;
    u32 size;
};
std::vector<DeferredSealRange> gDeferredSealTextRanges;

bool SkipUleb128(const uint8_t *&p, const uint8_t *end) {
    unsigned shift = 0;
    while (p < end) {
        const uint8_t byte = *p++;
        if ((byte & 0x80u) == 0) return true;
        shift += 7;
        if (shift >= 64) return false;
    }
    return false;
}

bool SkipSleb128(const uint8_t *&p, const uint8_t *end) {
    return SkipUleb128(p, end);
}

struct MachOSegmentSummary {
    uint32_t vmaddr;
    uint32_t vmsize;
    bool isExec;
};

bool RebaseStreamTouchesExec(const uint8_t *base, size_t imageSize,
                             uint32_t off, uint32_t size,
                             const std::vector<MachOSegmentSummary> &segs) {
    if (size == 0) return false;
    if (static_cast<uint64_t>(off) + size > imageSize) return true;
    const uint8_t *p = base + off;
    const uint8_t *end = p + size;
    while (p < end) {
        const uint8_t byte = *p++;
        const uint8_t opcode = byte & REBASE_OPCODE_MASK;
        const uint8_t imm = byte & REBASE_IMMEDIATE_MASK;
        switch (opcode) {
        case REBASE_OPCODE_DONE:
            return false;
        case REBASE_OPCODE_SET_TYPE_IMM:
        case REBASE_OPCODE_ADD_ADDR_IMM_SCALED:
        case REBASE_OPCODE_DO_REBASE_IMM_TIMES:
            break;
        case REBASE_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB:
            if (imm >= segs.size() || segs[imm].isExec) return true;
            if (!SkipUleb128(p, end)) return true;
            break;
        case REBASE_OPCODE_ADD_ADDR_ULEB:
        case REBASE_OPCODE_DO_REBASE_ULEB_TIMES:
        case REBASE_OPCODE_DO_REBASE_ADD_ADDR_ULEB:
            if (!SkipUleb128(p, end)) return true;
            break;
        case REBASE_OPCODE_DO_REBASE_ULEB_TIMES_SKIPPING_ULEB:
            if (!SkipUleb128(p, end) || !SkipUleb128(p, end)) return true;
            break;
        default:
            return true;
        }
    }
    return false;
}

bool BindStreamTouchesExec(const uint8_t *base, size_t imageSize,
                           uint32_t off, uint32_t size,
                           const std::vector<MachOSegmentSummary> &segs) {
    if (size == 0) return false;
    if (static_cast<uint64_t>(off) + size > imageSize) return true;
    const uint8_t *p = base + off;
    const uint8_t *end = p + size;
    while (p < end) {
        const uint8_t byte = *p++;
        const uint8_t opcode = byte & BIND_OPCODE_MASK;
        const uint8_t imm = byte & BIND_IMMEDIATE_MASK;
        switch (opcode) {
        case BIND_OPCODE_DONE:
        case BIND_OPCODE_SET_DYLIB_ORDINAL_IMM:
        case BIND_OPCODE_SET_DYLIB_SPECIAL_IMM:
        case BIND_OPCODE_SET_TYPE_IMM:
        case BIND_OPCODE_DO_BIND:
        case BIND_OPCODE_DO_BIND_ADD_ADDR_IMM_SCALED:
            break;
        case BIND_OPCODE_SET_DYLIB_ORDINAL_ULEB:
        case BIND_OPCODE_ADD_ADDR_ULEB:
        case BIND_OPCODE_DO_BIND_ADD_ADDR_ULEB:
            if (!SkipUleb128(p, end)) return true;
            break;
        case BIND_OPCODE_SET_ADDEND_SLEB:
            if (!SkipSleb128(p, end)) return true;
            break;
        case BIND_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB:
            if (imm >= segs.size() || segs[imm].isExec) return true;
            if (!SkipUleb128(p, end)) return true;
            break;
        case BIND_OPCODE_SET_SYMBOL_TRAILING_FLAGS_IMM:
            while (p < end && *p != 0) ++p;
            if (p >= end) return true;
            ++p;
            break;
        case BIND_OPCODE_DO_BIND_ULEB_TIMES_SKIPPING_ULEB:
            if (!SkipUleb128(p, end) || !SkipUleb128(p, end)) return true;
            break;
        default:
            return true;
        }
    }
    return false;
}

// Returns true if dyld may write into any executable segment (e.g. BioShock's
// 69 weak binds into __TEXT,__text). Clean images map __TEXT as RX immediately
// so batched translation replay works on dyld and the main binary; images with
// text relocations map RWX during dyld and seal RX on UIApplicationMain.
bool MachOExecutableSegmentsNeedWriteDuringDyld(
        const struct mach_header *header, size_t imageSize) {
    const uint8_t *base = reinterpret_cast<const uint8_t *>(header);
    std::vector<MachOSegmentSummary> segs;
    bool hasFirstNonZero = false;
    uint32_t firstNonZeroVmAddr = 0;
    const dyld_info_command *dyldInfo = nullptr;
    const dysymtab_command *dysymtab = nullptr;

    uintptr_t cur = reinterpret_cast<uintptr_t>(header) + sizeof(mach_header);
    for (uint32_t i = 0; i < header->ncmds; ++i) {
        const auto *lc = reinterpret_cast<const load_command *>(cur);
        if (lc->cmd == LC_SEGMENT) {
            segment_command seg = {};
            u32 fileMappingSize = 0;
            if (!LC32ReadSegmentCommand(reinterpret_cast<const uint8_t *>(lc),
                                         lc->cmdsize, imageSize, &seg, &fileMappingSize)) {
                return true;
            }
            const bool isPageZero = strncmp(seg.segname, "__PAGEZERO", 10) == 0;
            const bool isExec = (seg.initprot & PROT_EXEC) != 0;
            if (!isPageZero && !hasFirstNonZero) {
                hasFirstNonZero = true;
                firstNonZeroVmAddr = seg.vmaddr;
            }
            segs.push_back({seg.vmaddr, seg.vmsize, isExec});
            if (isExec && seg.nsects > 0) {
                const auto *sections = reinterpret_cast<const section *>(
                    reinterpret_cast<const uint8_t *>(lc) + sizeof(segment_command));
                for (uint32_t s = 0; s < seg.nsects; ++s) {
                    if (sections[s].nreloc > 0 ||
                        (sections[s].flags & (S_ATTR_EXT_RELOC | S_ATTR_LOC_RELOC)) != 0) {
                        return true;
                    }
                }
            }
        } else if ((lc->cmd == LC_DYLD_INFO || lc->cmd == LC_DYLD_INFO_ONLY) &&
                   lc->cmdsize >= sizeof(dyld_info_command)) {
            dyldInfo = reinterpret_cast<const dyld_info_command *>(lc);
        } else if (lc->cmd == LC_DYSYMTAB && lc->cmdsize >= sizeof(dysymtab_command)) {
            dysymtab = reinterpret_cast<const dysymtab_command *>(lc);
        }
        cur += lc->cmdsize;
    }

    if (dyldInfo) {
        if (RebaseStreamTouchesExec(base, imageSize, dyldInfo->rebase_off, dyldInfo->rebase_size, segs) ||
            BindStreamTouchesExec(base, imageSize, dyldInfo->bind_off, dyldInfo->bind_size, segs) ||
            BindStreamTouchesExec(base, imageSize, dyldInfo->weak_bind_off, dyldInfo->weak_bind_size, segs) ||
            BindStreamTouchesExec(base, imageSize, dyldInfo->lazy_bind_off, dyldInfo->lazy_bind_size, segs)) {
            return true;
        }
    }

    if (dysymtab && (dysymtab->nlocrel > 0 || dysymtab->nextrel > 0)) {
        auto relocsTouchExec = [&](uint32_t off, uint32_t count) -> bool {
            if (count == 0) return false;
            const uint64_t bytes = static_cast<uint64_t>(count) * sizeof(relocation_info);
            if (static_cast<uint64_t>(off) + bytes > imageSize) return true;
            const auto *relocs = reinterpret_cast<const relocation_info *>(base + off);
            for (uint32_t r = 0; r < count; ++r) {
                if ((relocs[r].r_address & R_SCATTERED) != 0) return true;
                const uint64_t addr = static_cast<uint64_t>(firstNonZeroVmAddr) +
                    static_cast<uint32_t>(relocs[r].r_address);
                for (const auto &seg : segs) {
                    if (seg.isExec && addr >= seg.vmaddr &&
                        addr < static_cast<uint64_t>(seg.vmaddr) + seg.vmsize) {
                        return true;
                    }
                }
            }
            return false;
        };
        if (relocsTouchExec(dysymtab->locreloff, dysymtab->nlocrel) ||
            relocsTouchExec(dysymtab->extreloff, dysymtab->nextrel)) {
            return true;
        }
    }

    return false;
}

constexpr u32 LC32DyldLoadAddress = 0x10000000u;
constexpr u32 LC32FallbackPieSlide = 0x11000000u;
constexpr u32 LC32LowPieMinSlide = 0x00004000u;

// Original 32-bit iOS maps PIE executables right above __PAGEZERO (0x1000 or
// 0x4000) with at most a small ASLR slide, so __TEXT/__DATA pointers stay
// below 0x01000000 (MSB 0x00). Mapping them at 0x11000000 exposes uninitialized
// byte bugs that expect MSB 0x00 (e.g. N.O.V.A. 3 comp 0x92 checkpoint saves).
// Prefer preferred VM addresses (slide 0) when all non-__PAGEZERO segments fit
// in [DYN_PAGE_SIZE, LC32DyldLoadAddress); use a 16 KiB slide when there is no
// __PAGEZERO; and fall back to fallbackSlide if the image would overlap dyld.
u32 ChooseMainExecutableSlide(const struct mach_header *header,
                              size_t imageSize, u32 fallbackSlide) {
    if (header->filetype == MH_EXECUTE && !(header->flags & MH_PIE)) {
        LC32_DEBUG_PRINTF(
            "LC32: mapping non-PIE executable at preferred addresses\n");
        return 0;
    }

    bool foundSegment = false;
    uint64_t minVmAddr = UINT64_MAX;
    uint64_t maxVmEnd = 0;
    uintptr_t cur = reinterpret_cast<uintptr_t>(header) + sizeof(mach_header);
    for (uint32_t i = 0; i < header->ncmds; ++i) {
        const auto *lc = reinterpret_cast<const load_command *>(cur);
        if (lc->cmd == LC_SEGMENT) {
            segment_command segment = {};
            u32 fileMappingSize = 0;
            if (!LC32ReadSegmentCommand(
                    reinterpret_cast<const uint8_t *>(lc),
                    lc->cmdsize, imageSize, &segment, &fileMappingSize)) {
                return fallbackSlide;
            }
            if (strncmp(segment.segname, "__PAGEZERO", 10) != 0 &&
                    segment.vmsize > 0) {
                const uint64_t segStart = segment.vmaddr;
                const uint64_t segEnd = segStart + segment.vmsize;
                if (!foundSegment || segStart < minVmAddr) {
                    minVmAddr = segStart;
                }
                if (!foundSegment || segEnd > maxVmEnd) {
                    maxVmEnd = segEnd;
                }
                foundSegment = true;
            }
        }
        cur += lc->cmdsize;
    }

    if (!foundSegment) {
        return fallbackSlide;
    }
    if (minVmAddr >= DYN_PAGE_SIZE && maxVmEnd <= LC32DyldLoadAddress) {
        return 0;
    }
    if (minVmAddr < DYN_PAGE_SIZE &&
            maxVmEnd <= LC32DyldLoadAddress - LC32LowPieMinSlide) {
        return LC32LowPieMinSlide;
    }
    if (minVmAddr >= fallbackSlide) {
        return 0;
    }
    return fallbackSlide;
}

}  // namespace

void LC32SealDeferredTextSegments() {
    if (gDeferredSealTextRanges.empty()) return;
    for (const auto &range : gDeferredSealTextRanges) {
        const int err = Dynarmic_mprotect(range.address, range.size, PROT_READ | PROT_EXEC);
        fprintf(stderr, "LC32: sealed deferred __TEXT 0x%08x+0x%x to RX (ret=%d)\n",
                range.address, range.size, err);
    }
    gDeferredSealTextRanges.clear();
}

u32 Dynarmic_map_file(bool isDyld, u32 target, const char *path) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        LC32MapFileFailure(path, strerror(errno));
    }

    struct stat fileInfo = {};
    if(fstat(fd, &fileInfo) != 0) {
        const int savedError = errno;
        close(fd);
        LC32MapFileFailure(path, strerror(savedError));
    }
    if(!S_ISREG(fileInfo.st_mode) || fileInfo.st_size <= 0 ||
            static_cast<uint64_t>(fileInfo.st_size) >
                SIZE_MAX - PAGE_SIZE) {
        close(fd);
        LC32MapFileFailure(path, "invalid file size");
    }
    const size_t fileSize = static_cast<size_t>(fileInfo.st_size);
    const size_t mappingSize = ALIGN_SIZE(fileSize);
    void *fileMapping = mmap(NULL, mappingSize,
        PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
    const int mappingError = errno;
    if(fileMapping == MAP_FAILED) {
        close(fd);
        LC32MapFileFailure(path, strerror(mappingError));
    }

    LC32MappedMachO selectedImage;
    if(!LC32SelectARMImage(
            static_cast<const uint8_t *>(fileMapping),
            fileSize, &selectedImage)) {
        close(fd);
        munmap(fileMapping, mappingSize);
        LC32MapFileFailure(path,
            "no valid ARM32 Mach-O slice");
    }
    uintptr_t map = selectedImage.address;
    
    // Map mach_header first
    //u32 addr = Dynarmic_direct_mmap(target, 0x1000, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, map, 0);
    
    // qXfer:libraries:read needs the complete host path so LLDB can load the
    // matching Mach-O and apply its symbols at the reported guest base.
    if(guestMappingLen >= 1000) {
        close(fd);
        munmap(fileMapping, mappingSize);
        LC32MapFileFailure(path, "guest image table is full");
    }
    guestMappings[guestMappingLen].name = strdup(path);
    if(guestMappings[guestMappingLen].name == nullptr) {
        close(fd);
        munmap(fileMapping, mappingSize);
        LC32MapFileFailure(path, "could not allocate the image path");
    }
    guestMappings[guestMappingLen].debuggerPathResolved = true;
    guestMappings[guestMappingLen].hostAddr = map;
    struct mach_header *header = (struct mach_header *)map;
    assert(header->magic == MH_MAGIC && header->cputype == CPU_TYPE_ARM);

    /*
     * LiveContainer's 64-bit patcher (or an external Mach-O patcher) converts
     * MH_EXECUTE to MH_DYLIB so an app can be dlopen()'d. If a 32-bit guest
     * main executable arrives with MH_DYLIB on disk, guest dyld/libobjc's
     * _read_images enters objc_slow_paranoid_metadata_debug and aborts with
     * "no main executable!", and non-PIE binaries would also miss the
     * preferred-address mapping check below. Restore MH_EXECUTE in our private
     * copy-on-write mapping before mapping segments.
     */
    if(!isDyld && header->filetype == MH_DYLIB) {
        header->filetype = MH_EXECUTE;
        fprintf(stderr,
            "LC32: main executable had MH_DYLIB filetype; restoring MH_EXECUTE in memory\n");
    }

    /*
     * A non-PIE executable is linked for its preferred VM addresses and may
     * contain absolute pointers with no rebase records.  PIE executables also
     * prefer their low Mach-O VM addresses (slide 0, below dyld at 0x10000000)
     * to match 32-bit iOS pointer ranges when their segments fit cleanly.
     */
    if(!isDyld && header->filetype == MH_EXECUTE) {
        target = ChooseMainExecutableSlide(header, selectedImage.size, target);
    }
    
    const bool execNeedsWriteDuringDyld =
        MachOExecutableSegmentsNeedWriteDuringDyld(header, selectedImage.size);
    uintptr_t cur = (uintptr_t)header + sizeof(mach_header);
    load_command *lc;
    int firstIndex = 0;
    u32 firstSegmentVMAddr = 0;
    bool foundHeaderSegment = false;
    u32 headerSegmentGuestAddress = 0;
    u32 headerSegmentFileSize = 0;
    bool foundEncryptionCommand = false;
    encryption_info_command encryption = {};
    bool foundCodeSignature = false;
    linkedit_data_command codeSignature = {};
    for (uint i = 0; i < header->ncmds; i++, cur += lc->cmdsize) {
        lc = (load_command *)cur;
        if(!isDyld && lc->cmd == LC_VERSION_MIN_IPHONEOS &&
                lc->cmdsize >= sizeof(version_min_command)) {
            guestExecutableSDKVersion =
                ((version_min_command *)lc)->sdk;
        } else if(!isDyld && lc->cmd == LC_BUILD_VERSION &&
                  lc->cmdsize >= sizeof(build_version_command)) {
            build_version_command *build =
                (build_version_command *)lc;
            if(build->platform == PLATFORM_IOS) {
                guestExecutableSDKVersion = build->sdk;
            }
        }
        if (lc->cmd == LC_SEGMENT) {
            segment_command segment = {};
            u32 fileMappingSize = 0;
            if(!LC32ReadSegmentCommand(
                    reinterpret_cast<const uint8_t *>(lc),
                    lc->cmdsize, selectedImage.size,
                    &segment, &fileMappingSize)) {
                LC32MapFileFailure(path,
                    "invalid LC_SEGMENT command");
            }
            if(!strncmp(segment.segname, "__PAGEZERO", 10)) {
                firstIndex = 1;
                continue;
            }
            if(segment.vmsize > segment.filesize) {
                // round up the page
                LC32_DEBUG_PRINTF("vmsize 0x%x != filesize 0x%x\n",
                    segment.vmsize, fileMappingSize);
                //abort();
            }
            if (isDyld && i == firstIndex && segment.vmaddr >= LC32DyldLoadAddress) {
                target = 0;
            }
            const uint64_t guestSegmentAddress64 =
                static_cast<uint64_t>(target) + segment.vmaddr;
            const uint64_t guestSegmentEnd =
                guestSegmentAddress64 + segment.vmsize;
            if(guestSegmentAddress64 > UINT32_MAX ||
                    guestSegmentEnd > UINT32_MAX ||
                    (guestSegmentAddress64 & DYN_PAGE_MASK) != 0) {
                LC32MapFileFailure(path,
                    "LC_SEGMENT guest address is out of range");
            }
            const u32 guestSegmentAddress =
                static_cast<u32>(guestSegmentAddress64);
            if(segment.fileoff == 0 && segment.filesize != 0) {
                if(foundHeaderSegment) {
                    LC32MapFileFailure(path,
                        "multiple file-backed header segments");
                }
                foundHeaderSegment = true;
                headerSegmentGuestAddress = guestSegmentAddress;
                headerSegmentFileSize = segment.filesize;
            }
            LC32_DEBUG_PRINTF("Mapping 0x%lx-0x%lx to 0x%x\n",
                map + segment.fileoff,
                map + segment.fileoff + segment.filesize,
                guestSegmentAddress);
            /*
             * Map clean executable segments (no relocations or weak binds
             * targeting __TEXT) directly as PROT_READ | PROT_EXEC so batched
             * translation replay validates dyld and the main binary without
             * scalar fallback. Debugger writes and code fixups write to the RW
             * host backing directly. Images with __TEXT relocations (e.g.
             * BioShock's weak binds) remain writable during dyld and seal RX
             * on UIApplicationMain.
             */
            const bool isReadOnlyExecSegment =
                (segment.initprot & PROT_EXEC) != 0 &&
                (segment.initprot & PROT_WRITE) == 0;
            const bool deferSeal = isReadOnlyExecSegment && execNeedsWriteDuringDyld;
            const int segmentProtection = (isReadOnlyExecSegment && !execNeedsWriteDuringDyld)
                ? (PROT_READ | PROT_EXEC)
                : (PROT_READ | PROT_WRITE | (segment.initprot & PROT_EXEC));
            if (deferSeal && segment.vmsize > 0) {
                gDeferredSealTextRanges.push_back({guestSegmentAddress, segment.vmsize});
            }
            u32 mappedAddr = 0;
            if(fileMappingSize > 0) {
                mappedAddr = Dynarmic_direct_mmap(
                    guestSegmentAddress, fileMappingSize,
                    segmentProtection,
                    MAP_FIXED | MAP_PRIVATE | MAP_ANONYMOUS,
                    reinterpret_cast<void *>(
                        map + segment.fileoff), 0);
                if(mappedAddr == UINT32_MAX) {
                    LC32MapFileFailure(path,
                        "could not map LC_SEGMENT file data");
                }
            }

            const u32 zeroFillSize =
                segment.vmsize - fileMappingSize;
            if(zeroFillSize > 0) {
                const u32 vmMappedAddr = Dynarmic_mmap(
                    guestSegmentAddress + fileMappingSize,
                    zeroFillSize, segmentProtection,
                    MAP_FIXED | MAP_PRIVATE | MAP_ANONYMOUS,
                    -1, 0);
                if(vmMappedAddr == UINT32_MAX) {
                    LC32MapFileFailure(path,
                        "could not map LC_SEGMENT zero-fill data");
                }
                if(fileMappingSize == 0) {
                    mappedAddr = vmMappedAddr;
                }
            }

            if (i == firstIndex) {
                guestMappings[guestMappingLen].start = mappedAddr;
                guestMappings[guestMappingLen].end =
                    static_cast<u32>(guestSegmentEnd);
                firstSegmentVMAddr = segment.vmaddr;
            }
        } else if (lc->cmd == LC_UNIXTHREAD) {
            arm_thread_state_t state = {};
            if(!LC32ReadARMThreadState(
                    reinterpret_cast<const uint8_t *>(lc),
                    lc->cmdsize, &state)) {
                LC32MapFileFailure(path,
                    "invalid LC_UNIXTHREAD command");
            }
            for (int i = 0; i < 13; i++) {
                threadHandle.jit->Regs()[i] = state.__r[i];
            }
            threadHandle.jit->Regs()[Reg::SP] = state.__sp;
            threadHandle.jit->Regs()[Reg::LR] = state.__lr;
            /*
             * The mapped header is also the header dyld consumes.  Sliding
             * the LC_UNIXTHREAD command in place makes dyld apply the slide a
             * second time and reject legacy executables as having no valid
             * entry point.  Only slide the emulator's initial register.
             */
            const uint64_t guestProgramCounter =
                static_cast<uint64_t>(state.__pc) + target;
            if(guestProgramCounter > UINT32_MAX) {
                LC32MapFileFailure(path,
                    "LC_UNIXTHREAD program counter is out of range");
            }
            threadHandle.jit->Regs()[Reg::PC] =
                static_cast<u32>(guestProgramCounter);
            threadHandle.jit->SetCpsr(state.__cpsr);
        } else if(!isDyld &&
                (lc->cmd == LC_ENCRYPTION_INFO ||
                 lc->cmd == LC_ENCRYPTION_INFO_64)) {
            if(foundEncryptionCommand) {
                LC32MapFileFailure(path,
                    "multiple encryption load commands");
            }
            memcpy(&encryption, lc, sizeof(encryption));
            foundEncryptionCommand = true;
        } else if(!isDyld && lc->cmd == LC_CODE_SIGNATURE) {
            if(foundCodeSignature ||
                    lc->cmdsize < sizeof(codeSignature)) {
                LC32MapFileFailure(path,
                    "invalid or duplicate code-signature command");
            }
            memcpy(&codeSignature, lc, sizeof(codeSignature));
            if(!LC32RangeFits(codeSignature.dataoff,
                    codeSignature.datasize, selectedImage.size)) {
                LC32MapFileFailure(path,
                    "code signature is outside the ARM32 slice");
            }
            foundCodeSignature = true;
        }
    }

    /*
     * dyld assumes that the kernel's exec path has already installed the
     * protected pager for the main executable. LiveExec32 maps that image
     * itself, so perform the equivalent remap after every file-backed guest
     * segment is present and before transferring control to guest dyld.
     * Images loaded later still use dyld's normal SYS_mremap_encrypted call.
     */
    if(!isDyld && foundEncryptionCommand &&
            encryption.cryptid != 0 && encryption.cryptsize != 0) {
        if(!foundHeaderSegment ||
                !LC32RangeFits(encryption.cryptoff,
                    encryption.cryptsize, headerSegmentFileSize)) {
            LC32MapFileFailure(path,
                "encrypted range is outside the header segment");
        }
        const uint64_t guestEncryptedAddress64 =
            static_cast<uint64_t>(headerSegmentGuestAddress) +
            encryption.cryptoff;
        if(guestEncryptedAddress64 > UINT32_MAX) {
            LC32MapFileFailure(path,
                "encrypted guest address is out of range");
        }
        const u32 guestEncryptedAddress =
            static_cast<u32>(guestEncryptedAddress64);

        /*
         * The kernel exec path registers the selected slice's embedded
         * signature before it installs the FairPlay pager. Only the injected
         * arm64 shim was registered when the host process was exec'd, so add
         * the preserved ARM32 signature explicitly. The signature offset is
         * relative to the Mach-O slice, while fs_file_start identifies that
         * slice in the universal file.
         */
        if(!foundCodeSignature || codeSignature.datasize == 0) {
            LC32MapFileFailure(path,
                "encrypted ARM32 slice has no code signature");
        }
        uint32_t embeddedSignatureLength = 0;
        if(!LC32ReadEmbeddedSignatureLength(
                reinterpret_cast<const uint8_t *>(map),
                selectedImage.size, codeSignature,
                &embeddedSignatureLength)) {
            LC32MapFileFailure(path,
                "encrypted ARM32 slice has a malformed code signature");
        }
        const uintptr_t selectedImageFileOffset =
            selectedImage.address -
            reinterpret_cast<uintptr_t>(fileMapping);
        fsignatures_t signatureRegistration = {};
        signatureRegistration.fs_file_start =
            static_cast<off_t>(selectedImageFileOffset);
        signatureRegistration.fs_blob_start =
            reinterpret_cast<void *>(
                static_cast<uintptr_t>(codeSignature.dataoff));
        signatureRegistration.fs_blob_size = embeddedSignatureLength;

        if(fcntl(fd, F_ADDFILESIGS_RETURN,
                &signatureRegistration) == -1) {
            const int savedErrno = errno;
            char message[256];
            snprintf(message, sizeof(message),
                "could not register ARM32 code signature: %s",
                strerror(savedErrno));
            LC32MapFileFailure(path, message);
        }
        const uint64_t encryptedRangeEnd =
            static_cast<uint64_t>(encryption.cryptoff) +
            encryption.cryptsize;
        if(signatureRegistration.fs_file_start < 0 ||
                static_cast<uint64_t>(
                    signatureRegistration.fs_file_start) <
                        encryptedRangeEnd) {
            LC32MapFileFailure(path,
                "ARM32 code signature does not cover the encrypted range");
        }

        /*
         * Guest segments normally point into the writable whole-file mapping
         * above so dyld and the debugger can patch them. XNU only accepts an
         * app-encryption remap from an executable vnode mapping, so create a
         * short-lived RX view beginning at the selected slice. A native arm64
         * process cannot ask mremap_encrypted to begin at an address inside a
         * 16K page without shifting crypto_start, so reject such an image
         * instead of decrypting the preceding file bytes.
         */
        const uint64_t selectedImageFileOffset64 =
            static_cast<uint64_t>(selectedImageFileOffset);
        if(selectedImageFileOffset64 > INT64_MAX ||
                encryptedRangeEnd > SIZE_MAX ||
                encryptedRangeEnd >
                    static_cast<uint64_t>(INT64_MAX) -
                        selectedImageFileOffset64) {
            LC32MapFileFailure(path,
                "encrypted ARM32 file offset is out of range");
        }
        if(vm_page_size == 0 ||
                (vm_page_size & (vm_page_size - 1)) != 0 ||
                (selectedImageFileOffset & (vm_page_size - 1)) != 0 ||
                (encryption.cryptoff & (vm_page_size - 1)) != 0) {
            LC32MapFileFailure(path,
                "encrypted ARM32 file offset is not host-page aligned");
        }
        const size_t decryptionMappingSize =
            static_cast<size_t>(encryptedRangeEnd);
        void *executableMapping = mmap(nullptr, decryptionMappingSize,
            PROT_READ | PROT_EXEC, MAP_PRIVATE, fd,
            static_cast<off_t>(selectedImageFileOffset));
        if(executableMapping == MAP_FAILED) {
            const int savedErrno = errno;
            char message[256];
            snprintf(message, sizeof(message),
                "could not create executable decryption mapping: %s",
                strerror(savedErrno));
            LC32MapFileFailure(path, message);
        }

        /*
         * The injected FAT wrapper moves a formerly thin ARM32 image away
         * from file offset zero, but FairPlay's page-key table remains
         * indexed by offsets in that original thin image. A direct mapping
         * would therefore decrypt with an extra selectedImageFileOffset and
         * eventually retry forever at the old encryption boundary.
         *
         * Instantiate a private shadow object for the complete slice prefix
         * before protecting the encrypted subrange. The shadow's offset zero
         * is the ARM32 Mach-O header, while its backing faults still fetch the
         * relocated ciphertext from the FAT file. XNU then supplies
         * slice-relative offsets to the decrypter, matching normal execution
         * of the original thin binary. The same-byte write leaves the mapped
         * contents unchanged; its only purpose is to force the MAP_PRIVATE
         * shadow into existence.
         */
        if(selectedImageFileOffset != 0) {
            if(mprotect(executableMapping, decryptionMappingSize,
                    PROT_READ | PROT_WRITE) != 0) {
                const int savedErrno = errno;
                (void)munmap(executableMapping,
                    decryptionMappingSize);
                char message[256];
                snprintf(message, sizeof(message),
                    "could not create ARM32 decryption shadow: %s",
                    strerror(savedErrno));
                LC32MapFileFailure(path, message);
            }
            auto *shadowTrigger =
                static_cast<volatile uint8_t *>(executableMapping);
            const uint8_t headerByte = shadowTrigger[0];
            shadowTrigger[0] = headerByte;
            if(mprotect(executableMapping, decryptionMappingSize,
                    PROT_READ | PROT_EXEC) != 0) {
                const int savedErrno = errno;
                (void)munmap(executableMapping,
                    decryptionMappingSize);
                char message[256];
                snprintf(message, sizeof(message),
                    "could not protect ARM32 decryption shadow: %s",
                    strerror(savedErrno));
                LC32MapFileFailure(path, message);
            }
        }
        const void *encryptedMapping =
            static_cast<const uint8_t *>(executableMapping) +
            encryption.cryptoff;
        const int decryptionError = Dynarmic_mremap_encrypted(
            guestEncryptedAddress, encryption.cryptsize,
            encryption.cryptid,
            static_cast<u32>(header->cputype),
            static_cast<u32>(header->cpusubtype),
            encryptedMapping);
        (void)munmap(executableMapping, decryptionMappingSize);
        if(decryptionError != 0) {
            char message[256];
            snprintf(message, sizeof(message),
                "could not decrypt main ARM32 image (cryptid %u): %s",
                encryption.cryptid, strerror(decryptionError));
            LC32MapFileFailure(path, message);
        }
        LC32_DEBUG_PRINTF("LC32: decrypted main executable range "
            "0x%08x-0x%08llx (cryptid %u)\n",
            guestEncryptedAddress,
            static_cast<unsigned long long>(
                guestEncryptedAddress64 + encryption.cryptsize),
            encryption.cryptid);
    }

    close(fd);
    
    const u32 imageSlide =
        guestMappings[guestMappingLen].start - firstSegmentVMAddr;
    if(isDyld) {
        const struct section *dyldInfoSection =
            getsectbynamefromheader(header, SEG_DATA, "__all_image_info");
        assert(dyldInfoSection != NULL);
        sharedHandle.dyld_info_section =
            (dyld_all_image_infos_32 *)(map + dyldInfoSection->offset);
        sharedHandle.dyld_info_guest_address =
            imageSlide + dyldInfoSection->addr;
        sharedHandle.dyld_load_address =
            guestMappings[guestMappingLen].start;
        // register a fake Mach port which is used to notify us about loading/unloading Mach-O libraries
        sharedHandle.dyld_info_section->notifyMachPorts[0] = -1;
    } else if(guestMappingLen == 0) {
        sharedHandle.main_executable_slide = imageSlide;
    }
    
    u32 addr = guestMappings[guestMappingLen].start;
    guestMappingLen++;
    ++guestMappingGeneration;
    return addr;
}

static std::string DefaultGuestRootPath(const char *argv0) {
    char resolvedExecutablePath[PATH_MAX];
    const char *executable = argv0 ? argv0 : "";
    if(argv0 != nullptr &&
            realpath(argv0, resolvedExecutablePath) != nullptr) {
        executable = resolvedExecutablePath;
    }

    std::string executablePath = executable;
    const size_t lastSlash = executablePath.rfind('/');
    if(lastSlash == std::string::npos) return "RootFS";
    return executablePath.substr(0, lastSlash + 1) + "RootFS";
}

static const char *ConfigureGuestThreadMode(const char *argv0) {
    const char *rootPath = getenv("ROOT_PATH");
    static std::string defaultRootPath;
    if(!rootPath || !rootPath[0]) {
        defaultRootPath = DefaultGuestRootPath(argv0);
        rootPath = defaultRootPath.c_str();
    }

    /*
     * The generated Objective-C frameworks use native NSThread objects for
     * cross-thread selector delivery.  That is only valid when each guest
     * pthread owns a host pthread/JIT.  Detect this bridge configuration by
     * its private LC32 framework, before Dynarmic caches the thread mode.
     * Full-system roots do not contain that framework, so their cooperative
     * scheduler remains the default.  An explicit environment setting always
     * wins, including NATIVE_GUEST_THREADS=0 for debugging either mode.
     */
    if(getenv("NATIVE_GUEST_THREADS") == NULL) {
        const std::string marker = std::string(rootPath) +
            "/System/Library/Frameworks/LC32.framework/LC32";
        if(access(marker.c_str(), F_OK) == 0) {
            setenv("NATIVE_GUEST_THREADS", "1", 0);
            fprintf(stderr,
                "LC32: enabling native guest threads for shim frameworks\n");
        }
    }
    return rootPath;
}

void setupPathEnvs(char* argv0) {
    char path[PATH_MAX];
    
    // resolve default rootfs path to /path/to/LiveExec32.app/RootFS
    const std::string defaultRootPath = DefaultGuestRootPath(argv0);
    snprintf(path, sizeof(path), "%s", defaultRootPath.c_str());
    setenv("ROOT_PATH", path, 0);
    const char *rootPath = getenv("ROOT_PATH");

    DebuggerConfigureForGuestRoot(rootPath);

    if (getuid() == 0) {
        chroot(rootPath);
        chdir("/");
    } else {
        chdir(rootPath);
        //sharedHandle.fs->addMountpoint("/rootfs", "/");
        sharedHandle.fs->addMountpoint("/", rootPath);
        sharedHandle.fs->addMountpoint("/dev", "/dev");
        // redirecting symlink doesn't work currently, so we add both
        sharedHandle.fs->addMountpoint("/private/var", "/private/var");
        sharedHandle.fs->addMountpoint("/var", "/var");
        LC32MountFoundationTemporaryDirectory();
    }
    
    // resolve default dyld path to ${ROOT_PATH}/usr/lib/dyld
    const char *guestDyldPath = "/usr/lib/dyld";
    sharedHandle.fs->pathGuestToHost(guestDyldPath, path);
    setenv("DYLD_PATH", path, 0);
}

/*
 * Before iOS 8 the bundle lived in HOME, so games reach their data as
 * <bundle>/../Documents (Starfront's replay.dat). Here the bundle is in
 * LiveContainer's Applications folder (or anywhere in the Simulator), so
 * that path missed and the game used the NULL file. Guest paths are
 * normalized lexically, which lets a guest-only alias send these siblings
 * to HOME. Existing host siblings are left alone.
 */
static void ExposeLegacyHomeBesideBundle(const std::string &guestHome,
                                         const char *executablePath,
                                         uint32_t sdkVersion) {
    if(sdkVersion >= 0x00080000 || guestHome.empty() ||
            executablePath == nullptr || executablePath[0] != '/') {
        return;
    }
    const std::string executable(executablePath);
    const size_t executableSlash = executable.find_last_of('/');
    if(executableSlash == 0 || executableSlash == std::string::npos) return;
    const std::string bundle = executable.substr(0, executableSlash);
    if(bundle.size() <= 4 ||
            bundle.compare(bundle.size() - 4, 4, ".app") != 0) {
        return;
    }
    const size_t bundleSlash = bundle.find_last_of('/');
    if(bundleSlash == 0 || bundleSlash == std::string::npos) return;
    const std::string parent = bundle.substr(0, bundleSlash);
    char resolvedParent[PATH_MAX];
    char resolvedHome[PATH_MAX];
    if(!realpath(parent.c_str(), resolvedParent) ||
            !realpath(guestHome.c_str(), resolvedHome) ||
            strcmp(resolvedParent, resolvedHome) == 0) {
        return;
    }
    std::vector<std::string> parents;
    parents.push_back(parent);
    if(parent.rfind("/private/var/", 0) == 0) {
        parents.push_back(parent.substr(strlen("/private")));
    } else if(parent.rfind("/var/", 0) == 0) {
        parents.push_back("/private" + parent);
    }
    for(const std::string &candidateParent : parents) {
        for(const char *name : {"Documents", "Library", "tmp"}) {
            const std::string sibling = candidateParent + "/" + name;
            struct stat metadata = {};
            if(lstat(sibling.c_str(), &metadata) == 0) continue;
            sharedHandle.fs->addGuestPathAlias(sibling, guestHome + "/" + name);
            LC32_DEBUG_PRINTF("legacy HOME alias %s -> %s/%s\n",
                sibling.c_str(), guestHome.c_str(), name);
        }
    }
}

/*
 * The reverse direction of the alias above: pre-iOS-8 games also rebuild
 * their bundle path as NSHomeDirectory() + "/<name>.app/..." (Death Rally
 * uses CFBundleDisplayName + ".app/Risoursa/" and fopen()s DeathRally.ini
 * there). LiveContainer names the bundle folder by bundle ID and keeps it
 * outside HOME, so map HOME/<name>.app and <bundle folder>/<name>.app to the
 * bundle for every name a game could have used: executable, CFBundleName and
 * CFBundleDisplayName.
 */
static void AddLegacyBundleNameCandidate(std::vector<std::string> &names,
                                         CFDictionaryRef info, CFStringRef key) {
    if(info == nullptr) return;
    CFTypeRef value = CFDictionaryGetValue(info, key);
    if(value == nullptr || CFGetTypeID(value) != CFStringGetTypeID()) return;
    char buffer[PATH_MAX];
    if(!CFStringGetCString((CFStringRef)value, buffer, sizeof(buffer),
            kCFStringEncodingUTF8)) {
        return;
    }
    names.push_back(buffer);
}

static void ExposeLegacyBundleInHome(const std::string &backingGuestHome,
                                     const std::string &presentedGuestHome,
                                     const char *executablePath,
                                     uint32_t sdkVersion,
                                     const std::vector<std::string> &bundleNames) {
    if(backingGuestHome.empty() || backingGuestHome == "/" ||
            executablePath == nullptr || executablePath[0] != '/') {
        return;
    }
    const std::string executable(executablePath);
    const size_t executableSlash = executable.find_last_of('/');
    if(executableSlash == 0 || executableSlash == std::string::npos) return;
    const std::string bundle = executable.substr(0, executableSlash);
    if(bundle.size() <= 4 ||
            bundle.compare(bundle.size() - 4, 4, ".app") != 0) {
        return;
    }
    char resolvedBundle[PATH_MAX];
    if(!realpath(bundle.c_str(), resolvedBundle)) return;

    std::vector<std::string> names;
    names.push_back(executable.substr(executableSlash + 1));
    names.insert(names.end(), bundleNames.begin(), bundleNames.end());

    // Before iOS 8 the bundle's folder was also HOME, so games reach their
    // data through it as well: Assassin's Creed chdir()s to the bundle URL
    // minus its last component and opens "<cwd>/AssassinsCreed.app/UK.bar".
    // LiveContainer's folder holds com.gameloft.AssassinsCreed.app instead,
    // so the bundle's parent needs the same names as HOME. The bundle kept
    // its own name in iOS 8+ too: Monster Hunter Freedom Unite (SDK 8.4) loads
    // its shaders from <resourcePath>/../<CFBundleName>.app/hxWelldoneShader
    // and reads a null program when they are missing.
    const size_t bundleSlash = bundle.find_last_of('/');
    const std::string bundleParent = bundleSlash != std::string::npos &&
        bundleSlash != 0 ? bundle.substr(0, bundleSlash) : std::string();

    // Guest code may see a /var path with or without the /private firmlink
    // prefix.
    std::vector<std::string> folders;
    auto addFolder = [&folders](const std::string &folder) {
        if(folder.empty() || folder == "/") return;
        folders.push_back(folder);
        if(folder.rfind("/private/var/", 0) == 0) {
            folders.push_back(folder.substr(strlen("/private")));
        } else if(folder.rfind("/var/", 0) == 0) {
            folders.push_back("/private" + folder);
        }
    };
    // From iOS 8 on the bundle no longer sat in HOME.
    if(sdkVersion < 0x00080000) {
        addFolder(backingGuestHome);
        if(!presentedGuestHome.empty() &&
                presentedGuestHome != backingGuestHome) {
            addFolder(presentedGuestHome);
        }
    }
    addFolder(bundleParent);
    std::vector<std::string> added;
    std::string besideBundle;
    for(const std::string &folder : folders)
    for(const std::string &name : names) {
        if(name.empty() || name == "." || name == ".." ||
                name.find('/') != std::string::npos) {
            continue;
        }
        const std::string alias = folder + "/" + name + ".app";
        if(alias == bundle) continue;
        bool duplicate = false;
        for(const std::string &existing : added) {
            if(existing == alias) duplicate = true;
        }
        if(duplicate) continue;
        // A real entry (the genuine pre-iOS-8 layout) wins over the alias.
        struct stat metadata = {};
        if(lstat(alias.c_str(), &metadata) == 0) continue;
        sharedHandle.fs->addGuestPathAlias(alias, bundle);
        added.push_back(alias);
        LC32_DEBUG_PRINTF("legacy bundle alias %s -> %s\n",
            alias.c_str(), bundle.c_str());
        if(folder == bundleParent) {
            if(!besideBundle.empty()) besideBundle += ", ";
            besideBundle += name + ".app";
        }
    }
    if(!besideBundle.empty()) {
        fprintf(stderr, "LC32: app bundle also reachable beside itself as %s\n",
            besideBundle.c_str());
    }
}

/*
 * LiveContainer offers no way to set environment variables for an app, so
 * LiveExec32 reads LC32_* settings from "LiveExec32.env" in LiveContainer's
 * Documents folder (the folder holding Applications/, visible in Files as
 * On My iPhone > LiveContainer). One KEY=VALUE per line; # starts a comment.
 * A variable already present in the real environment wins, and the first
 * file to set a variable wins over later ones.
 *
 * Per-game settings live beside it in LiveExec32-Games/<app folder>.env,
 * named after the installed .app folder without ".app" (LiveContainer names
 * it after the bundle identifier). They are read before LiveExec32.env, so
 * a game's own value overrides the global one. Between the two, a game's
 * Info.plist may carry an "LC32Environment" dictionary of LC32_ defaults:
 * patched IPAs use it to opt out of settings they were built around.
 */
namespace {

/* The folder holding Applications/ for this executable, or "". */
std::string LiveContainerRootForExecutable(const char *executablePath) {
    if(executablePath == nullptr) return {};
    const std::string executable(executablePath);
    const size_t applications = executable.rfind("/Applications/");
    if(applications == std::string::npos) return {};
    return executable.substr(0, applications);
}

/* "com.ea.deadspace.bv" for .../Applications/com.ea.deadspace.bv.app/x. */
std::string InstalledAppFolderName(const char *executablePath) {
    if(executablePath == nullptr) return {};
    const std::string executable(executablePath);
    const std::string marker = "/Applications/";
    const size_t applications = executable.rfind(marker);
    if(applications == std::string::npos) return {};
    const size_t begin = applications + marker.size();
    const size_t slash = executable.find('/', begin);
    if(slash == std::string::npos || slash == begin) return {};
    std::string folder = executable.substr(begin, slash - begin);
    const std::string suffix = ".app";
    if(folder.size() > suffix.size() &&
            folder.compare(folder.size() - suffix.size(), suffix.size(),
                suffix) == 0) {
        folder.erase(folder.size() - suffix.size());
    }
    return folder;
}

void SetEnvironmentDefault(const std::string &key, const std::string &value,
                           const char *source) {
    if(key.compare(0, 5, "LC32_") != 0 || key.size() <= 5) {
        fprintf(stderr, "LC32: %s: ignoring %s "
            "(only LC32_ settings are read)\n", source, key.c_str());
        return;
    }
    if(getenv(key.c_str()) != nullptr) return;
    setenv(key.c_str(), value.c_str(), 0);
    fprintf(stderr, "LC32: %s: %s=%s\n", source, key.c_str(), value.c_str());
}

void LoadEnvironmentFile(const std::string &path, const char *source) {
    FILE *file = fopen(path.c_str(), "r");
    if(file == nullptr) return;
    // Game and launcher usually share one folder; read each file once.
    static std::vector<std::pair<dev_t, ino_t>> loaded;
    struct stat metadata = {};
    if(fstat(fileno(file), &metadata) == 0) {
        for(const auto &entry : loaded) {
            if(entry.first == metadata.st_dev &&
                    entry.second == metadata.st_ino) {
                fclose(file);
                return;
            }
        }
        loaded.emplace_back(metadata.st_dev, metadata.st_ino);
    }
    char line[512];
    while(fgets(line, sizeof(line), file) != nullptr) {
        std::string text(line);
        const size_t comment = text.find('#');
        if(comment != std::string::npos) text.erase(comment);
        while(!text.empty() && isspace(static_cast<unsigned char>(text.back())))
            text.pop_back();
        size_t start = 0;
        while(start < text.size() &&
                isspace(static_cast<unsigned char>(text[start]))) start++;
        text.erase(0, start);
        const size_t equals = text.find('=');
        if(text.empty() || equals == std::string::npos) continue;
        std::string key = text.substr(0, equals);
        std::string value = text.substr(equals + 1);
        while(!key.empty() && isspace(static_cast<unsigned char>(key.back())))
            key.pop_back();
        while(!value.empty() && isspace(static_cast<unsigned char>(value.front())))
            value.erase(0, 1);
        SetEnvironmentDefault(key, value, source);
    }
    fclose(file);
}

void LoadUserEnvironmentFile(const char *executable) {
    const std::string root = LiveContainerRootForExecutable(executable);
    if(!root.empty()) LoadEnvironmentFile(root + "/LiveExec32.env",
        "LiveExec32.env");
}

void LoadGameEnvironmentFile(const char *rootExecutable,
                             const std::string &appFolder) {
    const std::string root = LiveContainerRootForExecutable(rootExecutable);
    if(root.empty() || appFolder.empty()) return;
    const std::string path = root + "/LiveExec32-Games/" + appFolder + ".env";
    LoadEnvironmentFile(path, "per-game settings");
}

std::string StringFromCFString(CFStringRef string) {
    if(string == nullptr || CFGetTypeID(string) != CFStringGetTypeID())
        return {};
    if(const char *direct = CFStringGetCStringPtr(string, kCFStringEncodingUTF8))
        return direct;
    const CFIndex size = CFStringGetMaximumSizeForEncoding(
        CFStringGetLength(string), kCFStringEncodingUTF8) + 1;
    std::vector<char> buffer(static_cast<size_t>(size));
    if(!CFStringGetCString(string, buffer.data(), size, kCFStringEncodingUTF8))
        return {};
    return buffer.data();
}

/* Info.plist LC32Environment = {LC32_NAME = value; ...}: defaults shipped
 * inside the IPA itself (string, number or boolean values), then
 * LiveExec32's own defaults for the bundle (LC32BuiltinGameSettings.h). */
void LoadBundleEnvironment(const char *guestExecutable, std::string &identifier,
                           std::vector<std::string> &bundleNames) {
    if(guestExecutable == nullptr) return;
    std::string plistPath(guestExecutable);
    const size_t slash = plistPath.rfind('/');
    if(slash == std::string::npos) return;
    plistPath.erase(slash);
    plistPath += "/Info.plist";
    FILE *file = fopen(plistPath.c_str(), "rb");
    if(file == nullptr) return;
    std::vector<UInt8> bytes;
    UInt8 chunk[16384];
    size_t count;
    while((count = fread(chunk, 1, sizeof(chunk), file)) > 0 &&
            bytes.size() < 8 * 1024 * 1024) {
        bytes.insert(bytes.end(), chunk, chunk + count);
    }
    fclose(file);
    if(bytes.empty()) return;
    CFDataRef data = CFDataCreate(kCFAllocatorDefault, bytes.data(),
        static_cast<CFIndex>(bytes.size()));
    if(data == nullptr) return;
    CFPropertyListRef plist = CFPropertyListCreateWithData(kCFAllocatorDefault,
        data, kCFPropertyListImmutable, nullptr, nullptr);
    CFRelease(data);
    if(plist == nullptr) return;
    if(CFGetTypeID(plist) == CFDictionaryGetTypeID()) {
        CFTypeRef environment = CFDictionaryGetValue(
            static_cast<CFDictionaryRef>(plist), CFSTR("LC32Environment"));
        if(environment != nullptr &&
                CFGetTypeID(environment) == CFDictionaryGetTypeID()) {
            CFDictionaryApplyFunction(static_cast<CFDictionaryRef>(environment),
                [](const void *key, const void *value, void *) {
                    const std::string name =
                        StringFromCFString(static_cast<CFStringRef>(key));
                    if(name.empty() || value == nullptr) return;
                    std::string text;
                    const CFTypeID type = CFGetTypeID(value);
                    if(type == CFStringGetTypeID()) {
                        text = StringFromCFString(
                            static_cast<CFStringRef>(value));
                    } else if(type == CFBooleanGetTypeID()) {
                        text = CFBooleanGetValue(
                            static_cast<CFBooleanRef>(value)) ? "1" : "0";
                    } else if(type == CFNumberGetTypeID()) {
                        double number = 0;
                        CFNumberGetValue(static_cast<CFNumberRef>(value),
                            kCFNumberDoubleType, &number);
                        char buffer[64];
                        snprintf(buffer, sizeof(buffer), "%g", number);
                        text = buffer;
                    } else {
                        return;
                    }
                    // Native code persistence is a launcher decision. An
                    // imported game's plist cannot opt the host into it.
                    if (name != "LC32_JIT_TRANSLATIONS")
                        SetEnvironmentDefault(name, text, "Info.plist");
                }, nullptr);
        }
        CFDictionaryRef info = static_cast<CFDictionaryRef>(plist);
        AddLegacyBundleNameCandidate(bundleNames, info, CFSTR("CFBundleExecutable"));
        AddLegacyBundleNameCandidate(bundleNames, info, CFSTR("CFBundleName"));
        AddLegacyBundleNameCandidate(bundleNames, info, CFSTR("CFBundleDisplayName"));
        identifier = StringFromCFString(
            static_cast<CFStringRef>(CFDictionaryGetValue(
                info, CFSTR("CFBundleIdentifier"))));
        for(const auto &setting : LC32BuiltinGameSettings) {
            if(identifier == setting.bundleIdentifier) {
                SetEnvironmentDefault(setting.key, setting.value,
                    "built-in game settings");
            }
        }
    }
    CFRelease(plist);
}

}  // namespace

static bool ShortHomeRequested() {
    const char *value = getenv("LC32_SHORT_HOME");
    return value != nullptr && value[0] != '\0' &&
        strcmp(value, "0") != 0 && strcasecmp(value, "false") != 0 &&
        strcasecmp(value, "no") != 0 && strcasecmp(value, "off") != 0;
}

int LC32RunGuest(int argc, char* argv[], char* envp[]) {
    if(argc < 2 || argv == nullptr || argv[0] == nullptr ||
            argv[1] == nullptr) {
        printf("Usage: %s <path> argv...\n",
            argv != nullptr && argv[0] != nullptr ?
                argv[0] : "LiveExec32");
        return 1;
    }

    const auto launchStart = LC32Launch::Clock::now();
    const char *rawOuterHome = getenv("LC_HOME_PATH");
    const std::string outerContainerHome =
        (rawOuterHome && rawOuterHome[0] == '/') ? rawOuterHome : "";
    const std::string configuredGuestHome =
        LC32GuestBootstrap::SelectConfiguredHomeDirectory(
            getenv("LC32_GUEST_HOME"), getenv("LC_HOME_PATH"),
            getenv("HOME"), TARGET_OS_SIMULATOR);

    /*
     * Snapshot explicit guest variables before any setenv call can replace
     * the process environment array.  The extra ENV component keeps this
     * operator-facing namespace separate from LC32_GUEST_HOME,
     * LC32_GUEST_EXECUTABLE, and other launcher/build controls.
     */
    auto guestEnvironmentSelection =
        LC32GuestBootstrap::CollectEnvironment(envp);
    for(const std::string &name :
            guestEnvironmentSelection.rejectedSourceNames) {
        fprintf(stderr,
            "LC32: ignoring malformed guest environment variable %s\n",
            name.c_str());
    }
    /*
     * Per-game files first, then the IPA's own defaults, then the global
     * files. The LiveExec32 app's settings screen writes next to the
     * Applications folder holding LiveExec32 itself; read that folder too,
     * for games kept in another LiveContainer folder (private vs. shared).
     * Files in the game's own folder win.
     */
    const std::string appFolder = InstalledAppFolderName(argv[1]);
    LoadGameEnvironmentFile(argv[1], appFolder);
    LoadGameEnvironmentFile(argv[0], appFolder);
    std::string identifier;
    std::vector<std::string> bundleNames;
    LoadBundleEnvironment(argv[1], identifier, bundleNames);
    LoadUserEnvironmentFile(argv[1]);
    LoadUserEnvironmentFile(argv[0]);
    LC32Launch::Begin(launchStart, configuredGuestHome, identifier, argv[1]);
    LC32Translations::Configure(configuredGuestHome, identifier, argv[1]);
    LC32ProfileInitialize();

#if TARGET_OS_SIMULATOR
    // Simulator data containers may be symlinked to a shorter /var path.
    // Keep native Foundation search URLs consistent with the resolved home
    // already used by guest Foundation and POSIX, without changing device
    // path spellings. Snapshot envp above before either setenv can replace it.
    if(!configuredGuestHome.empty() &&
            (setenv("HOME", configuredGuestHome.c_str(), 1) != 0 ||
             setenv("CFFIXED_USER_HOME", configuredGuestHome.c_str(), 1) != 0)) {
        fprintf(stderr, "LC32: could not configure simulator home: %s\n",
            strerror(errno));
        return 1;
    }
#endif
    
    // NativeGuestThreadsRequested() caches this setting during initialization.
    ConfigureGuestThreadMode(argv[0]);

    // initialize page table, callback, Jit objects, paths
    if (!Dynarmic_nativeInitialize()) {
        fprintf(stderr, "Failed to initialize Dynarmic.\n");
        return 1;
    }
    struct DynarmicRuntimeCleanup {
        ~DynarmicRuntimeCleanup() {
            Dynarmic_nativeDestroy();
        }
    } dynarmicRuntimeCleanup;
    setupPathEnvs(argv[0]);
    LC32Launch::Mark("paths-ready");
    
    // Make the executable and its adjacent bundle resources visible at the
    // path dyld publishes through _NSGetExecutablePath.  Without this mount,
    // guest file syscalls prepend ROOT_PATH to an absolute host-side argv[1],
    // causing CFBundleGetMainBundle() to return NULL.
    char resolvedExecPath[PATH_MAX];
    const char *execPath = argv[1];
    std::string guestHome = configuredGuestHome.empty() ?
        "/var/mobile" : configuredGuestHome;
    if (realpath(execPath, resolvedExecPath) != NULL) {
        execPath = resolvedExecPath;
        const char *lastSlash = strrchr(execPath, '/');
        if (lastSlash != NULL && lastSlash != execPath) {
            const std::string execDirectory(
                execPath, static_cast<size_t>(lastSlash - execPath));
            sharedHandle.fs->addMountpoint(execDirectory, execDirectory);
        }

        const std::string executablePath(execPath);
        const std::string documentsApplications = "/Documents/Applications/";
        const size_t applicationsOffset =
            executablePath.find(documentsApplications);
        if (configuredGuestHome.empty() &&
                applicationsOffset != std::string::npos &&
                applicationsOffset != 0) {
            guestHome = executablePath.substr(0, applicationsOffset);
            if (getuid() != 0) {
                sharedHandle.fs->addMountpoint(guestHome, guestHome);
            }
        }
    }
    const std::string backingGuestHome = guestHome;
    if(!configuredGuestHome.empty() && getuid() != 0) {
        sharedHandle.fs->addMountpoint(backingGuestHome, backingGuestHome);
    }
#if !TARGET_OS_SIMULATOR
    if(ShortHomeRequested() && !configuredGuestHome.empty() &&
            !outerContainerHome.empty() && getuid() != 0) {
        std::string shortHome;
        const int shortHomeError = LC32GuestBootstrap::EnsureShortHomeAlias(
            outerContainerHome, backingGuestHome, &shortHome);
        if(shortHomeError != 0) {
            fprintf(stderr, "LC32: could not create short home alias: %s\n",
                strerror(shortHomeError));
        } else if(!shortHome.empty()) {
            guestHome = shortHome;
            sharedHandle.fs->addMountpoint(guestHome, backingGuestHome);
            fprintf(stderr, "LC32: using short home %s (%zu bytes)\n",
                guestHome.c_str(), guestHome.size());
        }
    }
#endif
    setenv("LC32_GUEST_HOME", guestHome.c_str(), 1);

    /* Publish the executable only after its load commands have populated the
     * SDK version. UIKit uses presence of this environment value as the
     * readiness guard for caching legacy canvas policy, where SDK zero is a
     * meaningful value for early binaries rather than "not initialized". */
    guestExecutableSDKVersion = 0;
    LC32Launch::Mark("executable-start");
    u32 execAddr = Dynarmic_map_file(false, LC32FallbackPieSlide, execPath);
    LC32Launch::Mark("executable-mapped");
    // Bundle discovery also needs the legacy HOME alias in LiveContainer,
    // independently of the host SDK or UIKit's native compatibility mode.
    const int legacyLayoutError = LC32GuestBootstrap::EnsureLegacyBundleLayout(
        configuredGuestHome, execPath, guestExecutableSDKVersion);
    if(legacyLayoutError != 0) {
        fprintf(stderr, "LC32: could not expose the legacy app bundle in HOME: %s\n",
            strerror(legacyLayoutError));
    }
    ExposeLegacyHomeBesideBundle(backingGuestHome, execPath,
        guestExecutableSDKVersion);
    ExposeLegacyBundleInHome(backingGuestHome, guestHome, execPath,
        guestExecutableSDKVersion, bundleNames);
    setenv("LC32_GUEST_EXECUTABLE", execPath, 1);
    LC32ConfigureLegacyAppTransportSecurity(
        guestExecutableSDKVersion);
    
    // map dyld
    const char *dyldPath = getenv("DYLD_PATH");
    LC32_DEBUG_PRINTF("Loading dyld at DYLD_PATH %s\n", dyldPath);
    LC32Launch::Mark("dyld-start");
    Dynarmic_map_file(true, LC32DyldLoadAddress, dyldPath);
    LC32Launch::Mark("dyld-mapped");
    InstallGuestTracepointsFromEnvironment();
    Dynarmic_apply_guest_code_fixups();
    LC32Launch::Mark("images-mapped");
    LC32_DEBUG_PRINTF("entry point: 0x%x\n", threadHandle.jit->Regs()[15]);
    
    // commpage 0xffff4000+0x1000
    u32 commpage = Dynarmic_mmap(0xffff4000, 0x1000, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0);
    sharedHandle.ucb->MemoryWrite16(commpage + 0x1E, 3); // version
    sharedHandle.ucb->MemoryWrite32(commpage + 0x20, 0x9000);
    sharedHandle.ucb->MemoryWrite8(commpage + 0x22, 1); // number of CPUs
    sharedHandle.ucb->MemoryWrite8(commpage + 0x24, DYN_PAGE_BITS); // 32-bit page shift
    sharedHandle.ucb->MemoryWrite16(commpage + 0x26, 128); // cache line size, 32? 64?
    //sharedHandle.ucb->MemoryWrite32(commpage + 0x28, 128); // sched count
    sharedHandle.ucb->MemoryWrite8(commpage + 0x34, 1); // active CPU
    sharedHandle.ucb->MemoryWrite8(commpage + 0x35, 1); // physical CPU
    sharedHandle.ucb->MemoryWrite8(commpage + 0x36, 1); // logical CPU
    sharedHandle.ucb->MemoryWrite8(commpage + 0x37, DYN_PAGE_BITS); // kernel page shift
    sharedHandle.ucb->MemoryWrite32(commpage + 0x38, 0x40000000u); // max memory size, 1GB
    // TODO: mach time stuff
    //sharedHandle.ucb->MemoryWrite64(commpage + 0x40, 0x4141414141414141); // FIXME
    //sharedHandle.ucb->MemoryWrite64(commpage + 0x80, 0x41414141); // FIXME
    sharedHandle.ucb->MemoryWrite64(commpage + 0x84, 1); // dev firmware
    
    // allocate stack guards and stack buffer for dyld
    constexpr u32 InvalidGuestMapping = static_cast<u32>(-1);
    constexpr u32 DyldStackSize = 0xff000;
    constexpr u32 DyldStackGuardSize = 0x1000;
    constexpr u32 DyldStackMappingSize =
        DyldStackGuardSize + DyldStackSize + DyldStackGuardSize;
    const u32 dyldStackGuardStart = Dynarmic_mmap(
        0x80000000, DyldStackMappingSize, PROT_NONE,
        MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if(dyldStackGuardStart == InvalidGuestMapping) {
        fprintf(stderr, "LC32: could not allocate the guest initial stack\n");
        return 1;
    }
    const u32 dyldStack = dyldStackGuardStart + DyldStackGuardSize;
    if(Dynarmic_mprotect(
            dyldStack, DyldStackSize, PROT_READ | PROT_WRITE) != 0) {
        fprintf(stderr, "LC32: could not protect the guest initial stack\n");
        return 1;
    }

    std::vector<std::string> guestArguments;
    guestArguments.reserve(static_cast<size_t>(argc - 1));
    for(int index = 1; index < argc; index++) {
        guestArguments.emplace_back(argv[index] ? argv[index] : "");
    }

    std::vector<std::string> overriddenGuestEnvironmentNames;
    std::vector<std::string> guestEnvironment =
        LC32GuestBootstrap::FinalizeEnvironment(
            std::move(guestEnvironmentSelection), guestHome,
            getenv("NATIVE_GUEST_THREADS") ?: "0",
            &overriddenGuestEnvironmentNames);
    for(const std::string &name : overriddenGuestEnvironmentNames) {
        fprintf(stderr,
            "LC32: launcher value overrides forwarded guest variable %s\n",
            name.c_str());
    }

    char mainStackApple[128];
    const int mainStackLength = snprintf(
        mainStackApple, sizeof(mainStackApple),
        "main_stack=0x%x,0xff000,0x%x,0x100000",
        dyldStackGuardStart + 0x100000, dyldStackGuardStart);
    if(mainStackLength < 0 ||
            static_cast<size_t>(mainStackLength) >=
                sizeof(mainStackApple)) {
        fprintf(stderr, "LC32: could not format the guest stack metadata\n");
        return 1;
    }
    const std::vector<std::string> guestApple = {
        execPath,
        mainStackApple,
        "pfz=0xffffffff",
        "stack_guard=0xff39f7772c708a80",
        // Comment out the entropy entries to let dyld choose ASLR values.
        "malloc_entropy=0xf0ef08e3de46c995,0xd5adb183cbc1fed0",
    };

    LC32GuestBootstrap::InitialStackImage initialStack;
    std::string initialStackError;
    if(!LC32GuestBootstrap::BuildInitialStackImage(
            dyldStack, DyldStackSize, execAddr,
            guestArguments, guestEnvironment, guestApple,
            &initialStack, &initialStackError)) {
        fprintf(stderr, "LC32: could not build the guest initial stack: %s\n",
            initialStackError.c_str());
        return 1;
    }
    for(LC32GuestBootstrap::InitialStackString &string :
            initialStack.strings) {
        if(Dynarmic_mem_1write(
                string.address, string.value.size() + 1,
                string.value.data()) != 0) {
            fprintf(stderr,
                "LC32: could not write a guest launch string at 0x%x\n",
                string.address);
            return 1;
        }
    }
    if(Dynarmic_mem_1write(
            initialStack.stackPointer,
            initialStack.words.size() * sizeof(u32),
            reinterpret_cast<char *>(initialStack.words.data())) != 0) {
        fprintf(stderr, "LC32: could not write the guest initial stack table\n");
        return 1;
    }
    const u32 dyldStackPtr = initialStack.stackPointer;
    
    LC32_DEBUG_PRINTF("LC32: stack ptr now 0x%x\n", dyldStackPtr);
    
    // Go!
    Dynarmic_reg_1write(13, dyldStackPtr);

    Dynarmic_finishStartup();
    LC32Launch::Mark("guest-ready");
    const char *gdbListenAddress = getenv("GDB_LISTEN_ADDRESS");
    if (gdbListenAddress != NULL && gdbListenAddress[0] != '\0') {
        if (setupGDBStub(gdbListenAddress) != 0) {
            return -1;
        }

        Dynarmic_emu_1set_1debugger_1enabled(true);
        const bool gdbstubRan =
            gdbstub_run(&sharedHandle.gdbstub, (void *)&sharedHandle);
        const gdbstub_run_reason_t gdbstubReason =
            gdbstub_get_run_reason(&sharedHandle.gdbstub);

        /*
         * D and transport loss leave the inferior stopped but alive.  Remove
         * physical BKPT patches before releasing debugger all-stop; if even
         * one mapped site cannot be restored, do not risk executing it as an
         * application breakpoint.  A target which already exited needs no
         * resume and keeps the existing clean-exit path.
         */
        const bool targetExited =
            gdbstubReason == GDBSTUB_RUN_REASON_TARGET_EXITED;
        const bool breakpointsRestored = targetExited ||
            Dynarmic_debugger_remove_all_breakpoints();
        if (!breakpointsRestored) {
            /* Keep debugger all-stop asserted through target teardown. */
            gdbstub_close(&sharedHandle.gdbstub);
            fprintf(stderr,
                "LC32: refusing to resume after debugger shutdown: "
                "one or more guest breakpoints could not be restored\n");
            return -1;
        }
        gdbstub_close(&sharedHandle.gdbstub);
        Dynarmic_emu_1set_1debugger_1enabled(false);

        if (targetExited) {
            return gdbstubRan ? 0 : -1;
        }
        if (!gdbstubRan) {
            fprintf(stderr,
                "LC32: debugger stopped with error; resuming guest "
                "without the debugger\n");
        } else {
            fprintf(stderr,
                "LC32: debugger detached (reason=%d); resuming guest\n",
                (int)gdbstubReason);
        }
        const Dynarmic::HaltReason reason =
            Dynarmic_emu_1resume();
        fprintf(stderr,
            "LC32: top-level guest execution stopped: reason=0x%08x "
            "pc=0x%08x lr=0x%08x sp=0x%08x cpsr=0x%08x\n",
            static_cast<unsigned>(reason),
            threadHandle.jit->Regs()[Reg::PC],
            threadHandle.jit->Regs()[Reg::LR],
            threadHandle.jit->Regs()[Reg::SP],
            threadHandle.jit->Cpsr());
        fflush(stderr);
    } else {
        const Dynarmic::HaltReason reason =
            Dynarmic_emu_1start(threadHandle.jit->Regs()[15]);
        fprintf(stderr,
            "LC32: top-level guest execution stopped: reason=0x%08x "
            "pc=0x%08x lr=0x%08x sp=0x%08x cpsr=0x%08x\n",
            static_cast<unsigned>(reason),
            threadHandle.jit->Regs()[Reg::PC],
            threadHandle.jit->Regs()[Reg::LR],
            threadHandle.jit->Regs()[Reg::SP],
            threadHandle.jit->Cpsr());
        fflush(stderr);
    }
    return 0;
}
