#include "jit_snapshot.h"

#include <CommonCrypto/CommonHMAC.h>
#include <algorithm>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

namespace LC32Translations {
namespace {
Key Tag(const Key& key, const void* data, size_t size) {
    Key tag{};
    CCHmac(kCCHmacAlgSHA256, key.data(), key.size(), data, size, tag.data());
    return tag;
}

bool ReadAll(int fd, void* data, size_t size) {
    auto* p = static_cast<uint8_t*>(data);
    while (size) {
        const ssize_t n = read(fd, p, size);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        size -= n;
        p += n;
    }
    return true;
}

bool WriteAll(int fd, const void* data, size_t size) {
    auto* p = static_cast<const uint8_t*>(data);
    while (size) {
        const ssize_t n = write(fd, p, size);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        size -= n;
        p += n;
    }
    return true;
}
}  // namespace

SnapshotFile::~SnapshotFile() {
    if (directory >= 0) close(directory);
}

bool SnapshotFile::Open(const std::string& home, const std::string& bundle, const char* binary,
                        const BuildID& build, const Key& key) {
    struct stat st{};
    if (directory >= 0 || home.size() < 2 || home.front() != '/' || bundle.empty() ||
        !binary || stat(binary, &st) || !S_ISREG(st.st_mode)) return false;

    constexpr int flags = O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW;
    const int library = open((home + "/Library").c_str(), flags);
    if (library < 0) return false;
    if (!mkdirat(library, "Caches", 0700) || errno == EEXIST)
        directory = openat(library, "Caches", flags);
    close(library);
    if (directory < 0) return false;

    // One bounded file per game even after host or game updates. Bind its
    // signature to the loaded framework UUID and the executable generation.
    const auto game = Tag(key, bundle.data(), bundle.size());
    char filename[64];
    uint64_t suffix;
    std::memcpy(&suffix, game.data(), sizeof(suffix));
    snprintf(filename, sizeof(filename), "LC32-Translations-v2-%016llx",
             static_cast<unsigned long long>(suffix));
    name = filename;
    const char* codeFixesEnv = getenv("LC32_CODE_FIXES");
    const uint64_t codeFixesEnabled = (!codeFixesEnv || strcmp(codeFixesEnv, "0") != 0) ? 1 : 0;
    const uint64_t stamp[] = {static_cast<uint64_t>(st.st_ino), static_cast<uint64_t>(st.st_size),
        static_cast<uint64_t>(st.st_mtimespec.tv_sec), static_cast<uint64_t>(st.st_mtimespec.tv_nsec),
        codeFixesEnabled};
    const auto buildKey = Tag(game, build.data(), build.size());
    signingKey = Tag(buildKey, stamp, sizeof(stamp));
    return true;
}

SnapshotFile::Reader::Reader(const SnapshotFile& file)
    : file(file), fd(openat(file.directory, file.name.c_str(),
                           O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)) {
    struct stat st{};
    if (fd >= 0 && !fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_size > static_cast<off_t>(sizeof(Key)))
        bytes = static_cast<size_t>(st.st_size) - sizeof(Key);
}

SnapshotFile::Reader::~Reader() {
    if (fd >= 0) close(fd);
}

bool SnapshotFile::Reader::Read(void* context, std::byte* data, size_t size) {
    const auto& r = *static_cast<Reader*>(context);
    Key stored{};
    if (!size || size != r.bytes || !ReadAll(r.fd, stored.data(), stored.size())) return false;
    // Stream-read and HMAC in 1 MiB chunks so payload bytes stay hot in L2 cache.
    // A mapped file could be changed between verification and the last lookup.
    CCHmacContext ctx;
    CCHmacInit(&ctx, kCCHmacAlgSHA256, r.file.signingKey.data(), r.file.signingKey.size());
    constexpr size_t chunkBytes = 1u << 20;
    size_t offset = 0;
    while (offset < size) {
        const size_t n = std::min(chunkBytes, size - offset);
        if (!ReadAll(r.fd, data + offset, n)) return false;
        CCHmacUpdate(&ctx, data + offset, n);
        offset += n;
    }
    Key tag{};
    CCHmacFinal(&ctx, tag.data());
    return timingsafe_bcmp(tag.data(), stored.data(), tag.size()) == 0;
}

bool SnapshotFile::Save(const std::byte* data, size_t size) const {
    if (directory < 0 || !size) return false;
    const auto tag = Tag(signingKey, data, size);
    char temp[64];
    snprintf(temp, sizeof(temp), ".LC32-%08x%08x.tmp", arc4random(), arc4random());
    const int fd = openat(directory, temp, O_CREAT | O_EXCL | O_CLOEXEC | O_WRONLY | O_NOFOLLOW, 0600);
    if (fd < 0) return false;
    const bool wrote = WriteAll(fd, tag.data(), tag.size()) && WriteAll(fd, data, size);
    if (close(fd) == 0 && wrote && !renameat(directory, temp, directory, name.c_str())) return true;
    unlinkat(directory, temp, 0);
    return false;
}
}  // namespace LC32Translations
