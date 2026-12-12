#include "jit_snapshot.h"

#include <cassert>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <vector>
#include <unistd.h>

using namespace LC32Translations;
namespace fs = std::filesystem;

int main() {
    char scratch[] = "/tmp/lc32-jit-snapshot.XXXXXX";
    assert(mkdtemp(scratch));
    const fs::path root(scratch);
    const auto caches = root / "Library/Caches";
    const auto game = root / "guest";
    std::ofstream(game) << "guest";
    const BuildID build{1};
    const Key key{2};
    const std::vector<std::byte> data(131073, std::byte{0xa5});
    SnapshotFile file;
    const auto open = [&](SnapshotFile& f, BuildID id, Key k) {
        return f.Open(root.string(), "example.game", game.c_str(), id, k);
    };
    const auto load = [&](SnapshotFile& f) {
        SnapshotFile::Reader reader(f);
        std::vector<std::byte> out(data.size());
        return reader.Bytes() == out.size() &&
               SnapshotFile::Reader::Read(&reader, out.data(), out.size()) && out == data;
    };
    assert(!open(file, build, key));
    fs::create_directory(root / "Library");
    assert(open(file, build, key) && !load(file));
    assert(file.Save(data.data(), data.size()));
    const fs::path path = fs::directory_iterator(caches)->path();
    SnapshotFile next;
    assert(open(next, build, key) && load(next));
    SnapshotFile different;
    assert(open(different, BuildID{7}, key) && !load(different));
    SnapshotFile other;
    assert(open(other, build, Key{7}) && !load(other));

    // A reader opened during replacement retains the old complete file.
    SnapshotFile::Reader old(file);
    assert(file.Save(data.data(), 10));
    std::vector<std::byte> out(data.size());
    assert(SnapshotFile::Reader::Read(&old, out.data(), out.size()) && out == data);
    assert(!load(file));

    for (auto offset : {0, 32, 10000}) {
        assert(file.Save(data.data(), data.size()));
        std::fstream edit(path, std::ios::in | std::ios::out | std::ios::binary);
        edit.seekg(offset);
        const auto changed = edit.get() ^ 1;
        edit.seekp(offset);
        edit.put(static_cast<char>(changed));
        edit.close();
        assert(!load(file));
    }
    assert(file.Save(data.data(), data.size()));
    std::ofstream(game) << "updated guest";
    SnapshotFile updated;
    assert(open(updated, build, key) && !load(updated));

    fs::rename(path, root / "saved");
    fs::create_symlink(root / "saved", path);
    assert(!load(file));
    assert(file.Save(data.data(), 4));
    assert(!fs::is_symlink(path) && fs::file_size(root / "saved") == data.size() + key.size());
    fs::rename(caches, root / "elsewhere");
    fs::create_directory_symlink(root / "elsewhere", caches);
    SnapshotFile symlink;
    assert(!open(symlink, build, key));
    fs::remove_all(root);
}
