#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <string>

namespace LC32Translations {

// Only the launcher supplies the key. The cache file is replaceable, so
// never trust its contents or map any part of it as executable.
using Key = std::array<uint8_t, 32>;
using BuildID = std::array<uint8_t, 16>;
class SnapshotFile {
public:
    ~SnapshotFile();
    SnapshotFile() = default;
    SnapshotFile(const SnapshotFile&) = delete;
    SnapshotFile& operator=(const SnapshotFile&) = delete;

    bool Open(const std::string& home, const std::string& bundle, const char* binary,
              const BuildID& build, const Key& key);
    bool Save(const std::byte* data, size_t size) const;

    class Reader {
    public:
        explicit Reader(const SnapshotFile& file);
        ~Reader();
        Reader(const Reader&) = delete;
        Reader& operator=(const Reader&) = delete;
        size_t Bytes() const { return bytes; }
        static bool Read(void* context, std::byte* data, size_t size);

    private:
        const SnapshotFile& file;
        int fd;
        size_t bytes = 0;
    };

private:
    int directory = -1;
    std::string name;
    Key signingKey{};
};
}  // namespace LC32Translations
